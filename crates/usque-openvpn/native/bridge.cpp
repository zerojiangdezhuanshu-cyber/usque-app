#include "bridge.h"
#include <algorithm>
#include <atomic>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <vector>
#include <client/ovpncli.hpp>
#include <openvpn/asio/asiostop.hpp>
#include <openvpn/transport/client/extern/config.hpp>
#include <openvpn/tun/extern/config.hpp>
#include <openvpn/tun/builder/capture.hpp>
#include <openvpn/tun/tunmtu.hpp>

namespace {
using namespace openvpn;
constexpr size_t MAX_PACKETS = 256;
constexpr size_t MAX_BYTES = 4 * 1024 * 1024;
constexpr size_t MAX_PACKET = 65535;
// The pinned Core's default tcp-queue-limit drops plaintext above 64 queued
// transport packets, for both external TCP and UDP transports. The bridge
// raises the profile limit to 256 (see usque_ovpn_create) and applies
// backpressure at 128 queued packets, retaining the remaining bounded
// queue budget for the opposite direction and lifecycle events.
constexpr size_t MAX_TRANSPORT_PACKETS = 128;
enum EventKind : uint32_t { DIAL = 1, TRANSPORT = 2, PACKET = 3, NETWORK = 4, STATE = 5, STOPPED = 6 };
enum InputKind : uint32_t { RECEIVE_TRANSPORT = 1, SEND_IP = 2, TRANSPORT_CONNECTED = 3, TRANSPORT_FAILED = 4 };
class Transport;
class Tun;
class Client;

struct Message {
    usque_ovpn_event event{};
    std::vector<uint8_t> bytes;
};
struct Input {
    uint32_t kind;
    uint64_t generation;
    std::vector<uint8_t> bytes;
};

// Only input/output queues, readiness and the io_context publication cross
// threads. Protocol objects are accessed exclusively on the core's ASIO thread.
struct Shared {
    std::mutex mutex;
    std::deque<Message> output;
    std::deque<Input> input;
    size_t output_bytes = 0;
    size_t input_bytes = 0;
    size_t transport_packets = 0;
    size_t ip_packets = 0;
    size_t input_transport_packets = 0;
    size_t input_ip_packets = 0;
    openvpn_io::io_context *io = nullptr;
    Transport *transport = nullptr;
    Tun *tun = nullptr;
    uint64_t generation = 0;
    bool ready = false;
    bool scheduled = false;
    std::atomic<bool> stopping{false};
    // Shared outlives Client and its ASIO stop scope. A stop requested during
    // setup is delivered as soon as the core registers that scope.
    Stop stop_source;

    void request_stop() {
        stopping.store(true);
        stop_source.stop();
    }
    std::atomic<bool> finished{false};
    std::string remote;
    uint16_t port;
    usque_ovpn_notify notify;
    void *context;

    Shared(std::string remote_arg, uint16_t port_arg, usque_ovpn_notify notify_arg, void *context_arg)
        : remote(std::move(remote_arg)), port(port_arg), notify(notify_arg), context(context_arg) {}

    bool emit(Message message) {
        {
            std::lock_guard<std::mutex> lock(mutex);
            const bool data = message.event.kind == TRANSPORT || message.event.kind == PACKET;
            if (output.size() >= (data ? MAX_PACKETS - 8 : MAX_PACKETS)
                || message.bytes.size() > MAX_BYTES - output_bytes)
                return false;
            message.event.length = static_cast<uint32_t>(message.bytes.size());
            output_bytes += message.bytes.size();
            if (message.event.kind == TRANSPORT)
                ++transport_packets;
            if (message.event.kind == PACKET)
                ++ip_packets;
            output.push_back(std::move(message));
        }
        notify(context);
        return true;
    }

    bool emit_bytes(uint32_t kind, uint64_t gen, const uint8_t *data, size_t size) {
        if (size > MAX_PACKET)
            return false;
        Message message;
        message.event.kind = kind;
        message.event.generation = gen;
        if (size)
            message.bytes.assign(data, data + size);
        return emit(std::move(message));
    }

    // Called with mutex held. A bounded queue has at most one pending ASIO
    // drain, so the ASIO handler queue cannot become an unbounded second queue.
    void schedule_locked() {
        if (io && !scheduled) {
            scheduled = true;
            openvpn_io::post(*io, [this]() { drain(); });
        }
    }
    void drain();
};

void copy_address(char (&destination)[48], const std::string &source) {
    if (source.size() >= sizeof(destination))
        throw std::runtime_error("invalid network address");
    std::memcpy(destination, source.c_str(), source.size() + 1);
}

class Transport final : public TransportClient {
    Shared &shared;
    ExternalTransport::Config config;
    TransportClientParent *parent;
    openvpn_io::io_context &io;
    uint64_t generation = 0;
    bool halted = true;

  public:
    Transport(Shared &state, const ExternalTransport::Config &conf,
              openvpn_io::io_context &context, TransportClientParent *owner)
        : shared(state), config(conf), parent(owner), io(context) {}
    ~Transport() override { stop(); }

    void transport_start() override {
        if (!config.protocol.is_tcp() && !config.protocol.is_udp())
            throw std::runtime_error("unsupported OpenVPN transport");
        if (shared.stopping.load()) {
            parent->transport_error(Error::TCP_CONNECT_ERROR, "cancelled");
            return;
        }
        {
            std::lock_guard<std::mutex> lock(shared.mutex);
            generation = ++shared.generation;
            shared.io = &io;
            shared.transport = this;
            shared.ready = false;
            halted = false;
        }
        parent->transport_wait();
        if (!shared.emit_bytes(DIAL, generation, nullptr, 0))
            fail();
    }
    void connected() {
        if (!halted)
            parent->transport_connecting();
    }
    void fail() {
        if (halted)
            return;
        // One error per transport object: a queued TRANSPORT_FAILED racing
        // a receive exception must not report transport_error twice, and
        // no further packets may be emitted for the dead generation.
        // transport_start() clears this if the Core reuses the object.
        halted = true;
        // Match the Core's own TCP/UDP clients: a connect failure is
        // reported as UNDEF so ClientConnect restarts (new Dial generation)
        // instead of treating it as fatal. A transient WARP dial failure
        // must not burn the whole candidate/session; the caller's attempt
        // deadline still bounds total retries. The specific connect error
        // is recorded in stats only.
        config.stats->error(config.protocol.is_tcp() ? Error::TCP_CONNECT_ERROR
                                                     : Error::UDP_CONNECT_ERROR);
        parent->transport_error(Error::UNDEF, "WARP transport unavailable");
    }
    void receive(const std::vector<uint8_t> &data) {
        if (halted)
            return;
        try {
            BufferAllocated buffer;
            config.frame->prepare(config.protocol.is_tcp() ? Frame::READ_LINK_TCP : Frame::READ_LINK_UDP, buffer);
            buffer.write(data.data(), data.size());
            config.stats->inc_stat(SessionStats::BYTES_IN, data.size());
            config.stats->inc_stat(SessionStats::PACKETS_IN, 1);
            parent->transport_recv(buffer);
        } catch (const std::exception &) {
            fail();
        }
    }
    void writable() {
        if (!halted)
            parent->transport_needs_send();
    }
    bool transport_send_const(const Buffer &buffer) override {
        if (halted)
            return false;
        const bool sent = shared.emit_bytes(TRANSPORT, generation, buffer.c_data(), buffer.size());
        if (sent) {
            config.stats->inc_stat(SessionStats::BYTES_OUT, buffer.size());
            config.stats->inc_stat(SessionStats::PACKETS_OUT, 1);
        }
        return sent;
    }
    bool transport_send(BufferAllocated &buffer) override { return transport_send_const(buffer); }
    bool transport_has_send_queue() override { return true; }
    size_t transport_send_queue_size() override {
        std::lock_guard<std::mutex> lock(shared.mutex);
        return shared.transport_packets;
    }
    bool transport_send_queue_empty() override { return transport_send_queue_size() == 0; }
    void transport_stop_requeueing() override {}
    void reset_align_adjust(size_t) override {}
    IP::Addr server_endpoint_addr() const override { return IP::Addr(shared.remote); }
    unsigned short server_endpoint_port() const override { return shared.port; }
    void server_endpoint_info(std::string &host, std::string &port,
                              std::string &proto, std::string &ip) const override {
        host = shared.remote;
        port = std::to_string(shared.port);
        proto = config.protocol.str();
        ip = shared.remote;
    }
    Protocol transport_protocol() const override { return config.protocol; }
    void transport_reparent(TransportClientParent *owner) override { parent = owner; }
    void stop() override {
        halted = true;
        std::lock_guard<std::mutex> lock(shared.mutex);
        if (shared.transport == this) {
            shared.transport = nullptr;
            shared.ready = false;
            shared.io = nullptr;
            shared.scheduled = false;
        }
    }
};

class TransportFactory final : public TransportClientFactory {
    Shared &shared;
    ExternalTransport::Config config;
  public:
    TransportFactory(Shared &state, const ExternalTransport::Config &conf)
        : shared(state), config(conf) {}
    TransportClient::Ptr new_transport_client_obj(openvpn_io::io_context &io,
                                                  TransportClientParent *parent) override {
        return new Transport(shared, config, io, parent);
    }
    // Remote changes in PUSH_REPLY are deliberately not applied. A new remote
    // can only be selected through the application's pinned node selection.
};

class Tun final : public TunClient {
    Shared &shared;
    ExternalTun::Config config;
    TunClientParent &parent;
    TunProp::State properties;
    bool halted = true;
  public:
    Tun(Shared &state, const ExternalTun::Config &conf, TunClientParent &owner)
        : shared(state), config(conf), parent(owner) {
        // Native TUN backends supply the default when neither side sets MTU.
        // The memory backend must make the same choice explicitly.
        if (config.tun_prop.mtu == 0)
            config.tun_prop.mtu = TUN_MTU_DEFAULT;
    }
    ~Tun() override { stop(); }
    void tun_start(const OptionList &options, TransportClient &transport, CryptoDCSettings &) override {
        // Capture only: this builder has no route, DNS or interface side effects.
        TunBuilderCapture capture;
        TunProp::configure_builder(&capture, &properties, config.stats.get(),
                                   transport.server_endpoint_addr(), config.tun_prop,
                                   options, nullptr, true);
        // TunProp::State only records MTU for a pushed tun-mtu option. Capture
        // contains the effective local/default/pushed value in all cases.
        properties.mtu = capture.mtu;
        Message message;
        message.event.kind = NETWORK;
        if (properties.vpn_ip4_addr.defined())
            copy_address(message.event.ipv4, properties.vpn_ip4_addr.to_string());
        if (properties.vpn_ip6_addr.defined())
            copy_address(message.event.ipv6, properties.vpn_ip6_addr.to_string());
        message.event.mtu = static_cast<uint32_t>(properties.mtu);
        size_t dns_index = 0;
        for (const auto &entry : capture.dns_options.servers) {
            for (const auto &address : entry.second.addresses) {
                if (dns_index < 8)
                    copy_address(message.event.dns[dns_index++], address.address);
            }
        }
        {
            std::lock_guard<std::mutex> lock(shared.mutex);
            halted = false;
            shared.tun = this;
            message.event.generation = shared.generation;
        }
        if (!shared.emit(std::move(message)))
            throw std::runtime_error("network event queue full");
        parent.tun_connected();
    }
    bool tun_send(BufferAllocated &buffer) override {
        if (halted)
            return false;
        uint64_t gen;
        {
            std::lock_guard<std::mutex> lock(shared.mutex);
            gen = shared.generation;
        }
        const bool sent = shared.emit_bytes(PACKET, gen, buffer.c_data(), buffer.size());
        if (sent) {
            config.stats->inc_stat(SessionStats::TUN_BYTES_OUT, buffer.size());
            config.stats->inc_stat(SessionStats::TUN_PACKETS_OUT, 1);
        }
        return sent;
    }
    void receive(const std::vector<uint8_t> &data) {
        if (halted)
            return;
        try {
            BufferAllocated buffer;
            config.frame->prepare(Frame::READ_TUN, buffer);
            buffer.write(data.data(), data.size());
            config.stats->inc_stat(SessionStats::TUN_BYTES_IN, data.size());
            config.stats->inc_stat(SessionStats::TUN_PACKETS_IN, 1);
            parent.tun_recv(buffer);
        } catch (const std::exception &) {
            // Report once; every later packet would otherwise re-enter
            // tun_error on an already-failing session.
            halted = true;
            parent.tun_error(Error::TUN_READ_ERROR, "invalid IP packet");
        }
    }
    std::string tun_name() const override { return "Usque memory TUN"; }
    std::string vpn_ip4() const override {
        return properties.vpn_ip4_addr.defined() ? properties.vpn_ip4_addr.to_string() : "";
    }
    std::string vpn_ip6() const override {
        return properties.vpn_ip6_addr.defined() ? properties.vpn_ip6_addr.to_string() : "";
    }
    int vpn_mtu() const override { return properties.mtu; }
    void set_disconnect() override { stop(); }
    void stop() override {
        halted = true;
        std::lock_guard<std::mutex> lock(shared.mutex);
        if (shared.tun == this) {
            shared.tun = nullptr;
            shared.ready = false;
        }
    }
};

class TunFactory final : public TunClientFactory {
    Shared &shared;
    ExternalTun::Config config;
  public:
    TunFactory(Shared &state, const ExternalTun::Config &conf) : shared(state), config(conf) {}
    TunClient::Ptr new_tun_client_obj(openvpn_io::io_context &, TunClientParent &parent,
                                      TransportClient *) override { return new Tun(shared, config, parent); }
    bool supports_epoch_data() override { return true; }
};

void Shared::drain() {
    for (size_t dispatched = 0; dispatched < MAX_PACKETS; ++dispatched) {
        Input next;
        // Parent callbacks can replace a protocol object synchronously. Keep
        // its intrusive reference until this dispatch returns on the core thread.
        RCPtr<Transport> current_transport;
        RCPtr<Tun> current_tun;
        bool can_send_ip;
        bool empty;
        {
            std::unique_lock<std::mutex> lock(mutex);
            current_transport = transport;
            current_tun = tun;
            can_send_ip = ready;
            // Hold data in the bounded input queue until its output direction
            // can advance. Scan past a blocked direction so the opposite one
            // and lifecycle notifications remain live. Reserve eight output
            // slots for control and half the data budget per busy direction.
            auto available = [this](const Input& packet) {
                if (packet.generation != generation || packet.kind == TRANSPORT_CONNECTED || packet.kind == TRANSPORT_FAILED) return true;
                if (output.size() >= MAX_PACKETS - 8 || output_bytes > MAX_BYTES - MAX_PACKET) return false;
                if (packet.kind == SEND_IP) return transport_packets < MAX_TRANSPORT_PACKETS;
                return ip_packets < (MAX_PACKETS - 8) / 2;
            };
            auto selected = std::find_if(input.begin(), input.end(), available);
            empty = input.empty();
            if (selected == input.end() && !empty) {
                scheduled = false;
                lock.unlock();
                notify(context);
                return;
            }
            if (empty) {
                scheduled = false;
            } else {
                next = std::move(*selected);
                input.erase(selected);
                input_bytes -= next.bytes.size();
                if (next.kind == RECEIVE_TRANSPORT) --input_transport_packets;
                if (next.kind == SEND_IP) --input_ip_packets;
                if (next.generation != generation)
                    continue;
            }
        }
        if (empty) {
            if (current_transport)
                current_transport->writable();
            notify(context);
            return;
        }
        if (stopping.load())
            continue;
        switch (next.kind) {
        case RECEIVE_TRANSPORT:
            if (current_transport) current_transport->receive(next.bytes);
            break;
        case SEND_IP:
            if (current_tun && can_send_ip) current_tun->receive(next.bytes);
            break;
        case TRANSPORT_CONNECTED:
            if (current_transport) current_transport->connected();
            break;
        case TRANSPORT_FAILED:
            if (current_transport) current_transport->fail();
            break;
        }
    }
    // Repost a bounded drain so timers and stop handlers get an ASIO turn.
    {
        std::lock_guard<std::mutex> lock(mutex);
        scheduled = false;
        if (!input.empty()) schedule_locked();
    }
    notify(context);
}

class Client final : public ClientAPI::OpenVPNClient {
    Shared &shared;
  public:
    explicit Client(Shared &state) : shared(state) {}
    Stop *get_async_stop() override { return &shared.stop_source; }
    TransportClientFactory *new_transport_factory(const ExternalTransport::Config &conf) override {
        if (!conf.protocol.is_tcp() && !conf.protocol.is_udp())
            throw std::runtime_error("unsupported transport");
        return new TransportFactory(shared, conf);
    }
    TunClientFactory *new_tun_factory(const ExternalTun::Config &conf, const OptionList &) override {
        return new TunFactory(shared, conf);
    }
    bool socket_protect(openvpn_io::detail::socket_type, std::string, bool) override { return false; }
    bool pause_on_connection_timeout() override { return false; }
    void log(const ClientAPI::LogInfo &) override {}
    void acc_event(const ClientAPI::AppCustomControlMessageEvent &) override {}
    void external_pki_cert_request(ClientAPI::ExternalPKICertRequest &request) override { request.error = true; }
    void external_pki_sign_request(ClientAPI::ExternalPKISignRequest &request) override { request.error = true; }
    void event(const ClientAPI::Event &event) override {
        Message message;
        message.event.kind = STATE;
        message.event.code = event.fatal ? 2 : event.error ? 1 : 0;
        // Names are library enum labels, not peer-supplied info/log strings.
        const auto name = event.name.substr(0, 96);
        message.bytes.assign(name.begin(), name.end());
        {
            std::lock_guard<std::mutex> lock(shared.mutex);
            if (event.name == "CONNECTED") shared.ready = true;
            else if (event.name == "RECONNECTING" || event.name == "DISCONNECTED" || event.error)
                shared.ready = false;
            message.event.generation = shared.generation;
        }
        if (!shared.emit(std::move(message)))
            shared.request_stop();
    }
};

// Timer floors for a profile that will run over the caller's WARP transport.
// OpenVPN3 ignores the profile's connect-timeout directive; the only
// whole-connect timer is connTimeout, and it starts before the WARP dial
// (the caller's TCP dial alone may take 15s) and is not restarted by a
// server-poll restart. Honour the profile value but clamp it to 15..60s
// (default 30s): a Buff "fast failover" 8s would kill handshakes that
// merely had a slow dial.
//
// server-poll also counts from attempt start, including the dial, and
// fires until the first server packet arrives. Its floor must therefore
// clear a slow dial plus handshake, yet stay below connTimeout so a poll
// restart (recoverable) pre-empts the fatal connection timeout: the floor
// is clamp(connTimeout - 5, 12, 20). A flat 12s floor restarted attempts
// whose dial was still legitimately in flight, then connTimeout killed
// the session mid-retry.
//
// Floors rewrite values the profile already carries (the chain allowlist
// passes server-poll-timeout through, so a Buff 3-5s poll would
// otherwise survive); lines are rebuilt only when a value is raised and
// everything else, including inline blocks, is copied verbatim. Defaults
// the allowlist cannot express are appended. hand-window must outlive
// connTimeout. tcp-queue-limit is the real send-buffer knob for the
// external transport; sndbuf/rcvbuf are ignored by OpenVPN3. reneg-sec
// is deliberately not floored: a short interval may be required by the
// server, and a pushed value overrides the profile anyway. Profile
// ping/ping-restart/keepalive are pull-only in OpenVPN3 and ignored, so
// they are not floored either.
std::string rewrite_profile_timers(const std::string &content, int &conn_timeout) {
    struct Line {
        std::string text;
        std::string name;
        int value = 0;
        bool directive = false;
    };
    std::vector<Line> lines;
    bool in_block = false;
    conn_timeout = 30;
    size_t pos = 0;
    while (pos < content.size()) {
        const size_t eol = content.find('\n', pos);
        Line line;
        line.text = content.substr(
            pos, (eol == std::string::npos ? content.size() : eol) - pos);
        pos = eol == std::string::npos ? content.size() : eol + 1;
        const size_t first = line.text.find_first_not_of(" \t\r");
        if (first != std::string::npos && line.text[first] != '#'
            && line.text[first] != ';') {
            if (line.text[first] == '<') {
                in_block = line.text.compare(first, 2, "</") != 0;
            } else if (!in_block) {
                const size_t sep = line.text.find_first_of(" \t\r", first);
                line.name = line.text.substr(first, sep - first);
                line.value = sep == std::string::npos
                                 ? 0
                                 : std::atoi(line.text.c_str() + sep);
                line.directive = true;
                if (line.name == "connect-timeout" && line.value > 0)
                    conn_timeout = std::clamp(line.value, 15, 60);
            }
        }
        lines.push_back(std::move(line));
    }
    const int poll_floor = std::clamp(conn_timeout - 5, 12, 20);
    bool has_server_poll = false, has_queue_limit = false, has_hand_window = false;
    std::string rewritten;
    rewritten.reserve(content.size() + 64);
    for (const Line &line : lines) {
        std::string emitted = line.text;
        if (line.directive) {
            const auto floor_directive = [&](const char *directive, int floor,
                                             bool &present) {
                if (line.name != directive)
                    return;
                present = true;
                if (line.value > 0 && line.value < floor)
                    emitted = std::string(directive) + " " + std::to_string(floor);
            };
            floor_directive("server-poll-timeout", poll_floor, has_server_poll);
            floor_directive("hand-window", 120, has_hand_window);
            floor_directive("tcp-queue-limit", 256, has_queue_limit);
        }
        rewritten += emitted;
        rewritten += '\n';
    }
    if (!has_server_poll)
        rewritten += "server-poll-timeout " + std::to_string(poll_floor) + "\n";
    if (!has_hand_window) rewritten += "hand-window 120\n";
    if (!has_queue_limit) rewritten += "tcp-queue-limit 256\n";
    return rewritten;
}
} // namespace

struct usque_ovpn_session {
    Shared shared;
    Client client;
    usque_ovpn_session(std::string remote, uint16_t port, usque_ovpn_notify notify, void *context)
        : shared(std::move(remote), port, notify, context), client(shared) {}
};

extern "C" usque_ovpn_session *usque_ovpn_create(const uint8_t *config, size_t length,
                                                 const char *remote, uint16_t port,
                                                 const char *username, const char *password, const char *key_password, uint32_t disable_client_cert,
                                                 usque_ovpn_notify notify, void *context) {
    try {
        if (!config || !length || length > 128 * 1024 || !remote || !port || !notify)
            return nullptr;
        auto session = std::make_unique<usque_ovpn_session>(remote, port, notify, context);
        ClientAPI::Config settings;
        settings.content.assign(reinterpret_cast<const char *>(config), length);
        settings.serverOverride = remote;
        settings.portOverride = std::to_string(port);
        // See rewrite_profile_timers: connTimeout and the server-poll
        // floor are derived together so a slow WARP dial cannot
        // restart-loop into the fatal connection timeout.
        settings.content = rewrite_profile_timers(settings.content, settings.connTimeout);
        settings.tunPersist = false;
        settings.compressionMode = "no";
        // The allowlisted profile always sets a minimum of TLS 1.2 or 1.3.
        // Preserve a stronger profile minimum instead of overriding it.
        settings.enableNonPreferredDCAlgorithms = true;
        settings.enableLegacyAlgorithms = false;
        settings.retryOnAuthFailed = false;
        settings.disableClientCert = disable_client_cert != 0;
        // A tick already queued when DISCONNECTED cancels its timer can
        // reschedule itself forever, keeping connect() and runtime drop alive.
        settings.clockTickMS = 0;
        settings.privateKeyPassword = key_password ? key_password : "";
        auto evaluated = session->client.eval_config(settings);
        std::fill(settings.content.begin(), settings.content.end(), '\0');
        std::fill(settings.privateKeyPassword.begin(), settings.privateKeyPassword.end(), '\0');
        if (evaluated.error)
            return nullptr;
        if (username && *username) {
            ClientAPI::ProvideCreds credentials;
            credentials.username = username;
            credentials.password = password ? password : "";
            const auto result = session->client.provide_creds(credentials);
            std::fill(credentials.username.begin(), credentials.username.end(), '\0');
            std::fill(credentials.password.begin(), credentials.password.end(), '\0');
            if (result.error) return nullptr;
        }
        return session.release();
    } catch (...) { return nullptr; }
}

extern "C" int usque_ovpn_run(usque_ovpn_session *session) {
    if (!session) return -1;
    int result = 0;
    try {
        if (!session->shared.stopping.load())
            result = session->client.connect().error ? -1 : 0;
    } catch (...) { result = -1; }
    {
        std::lock_guard<std::mutex> lock(session->shared.mutex);
        session->shared.io = nullptr;
        session->shared.transport = nullptr;
        session->shared.tun = nullptr;
        session->shared.ready = false;
        session->shared.finished.store(true);
    }
    session->shared.notify(session->shared.context);
    return result;
}

extern "C" void usque_ovpn_stop(usque_ovpn_session *session) {
    if (!session) return;
    try { session->shared.request_stop(); } catch (...) {}
}
extern "C" void usque_ovpn_destroy(usque_ovpn_session *session) { delete session; }

extern "C" int usque_ovpn_push(usque_ovpn_session *session, uint32_t kind, uint64_t generation,
                               const uint8_t *data, size_t length) {
    try {
        if (!session || kind < RECEIVE_TRANSPORT || kind > TRANSPORT_FAILED || length > MAX_PACKET
            || (length && !data)) return -1;
        auto &shared = session->shared;
        std::lock_guard<std::mutex> lock(shared.mutex);
        if (shared.stopping.load() || !shared.io || generation != shared.generation
            || (kind == SEND_IP && !shared.ready)) return -1;
        const bool data_packet = kind == RECEIVE_TRANSPORT || kind == SEND_IP;
        if (shared.input.size() >= (data_packet ? MAX_PACKETS - 8 : MAX_PACKETS)
            || length > MAX_BYTES - shared.input_bytes
            || (kind == RECEIVE_TRANSPORT && shared.input_transport_packets >= (MAX_PACKETS - 8) / 2)
            || (kind == SEND_IP && shared.input_ip_packets >= (MAX_PACKETS - 8) / 2)) return 0;
        Input input{kind, generation, {}};
        if (length) input.bytes.assign(data, data + length);
        shared.input_bytes += length;
        if (kind == RECEIVE_TRANSPORT) ++shared.input_transport_packets;
        if (kind == SEND_IP) ++shared.input_ip_packets;
        shared.input.push_back(std::move(input));
        shared.schedule_locked();
        return 1;
    } catch (...) { return -1; }
}

extern "C" int usque_ovpn_pop(usque_ovpn_session *session, usque_ovpn_event *event,
                              uint8_t *data, size_t capacity) {
    return usque_ovpn_pop_filtered(session, event, data, capacity, UINT32_MAX);
}
extern "C" int usque_ovpn_pop_filtered(usque_ovpn_session *session, usque_ovpn_event *event,
                                       uint8_t *data, size_t capacity, uint32_t mask) {
    try {
        if (!session || !event || !data) return -1;
        auto &shared = session->shared;
        std::lock_guard<std::mutex> lock(shared.mutex);
        auto selected = std::find_if(shared.output.begin(), shared.output.end(),
                                    [mask](const Message& m) { return (mask & (1u << m.event.kind)) != 0; });
        if (selected == shared.output.end()) {
            if (!shared.finished.load()) return 0;
            *event = {};
            event->kind = STOPPED;
            return 1;
        }
        const auto &message = *selected;
        if (message.bytes.size() > capacity) return -1;
        *event = message.event;
        if (!message.bytes.empty()) std::memcpy(data, message.bytes.data(), message.bytes.size());
        shared.output_bytes -= message.bytes.size();
        if (message.event.kind == TRANSPORT) --shared.transport_packets;
        if (message.event.kind == PACKET) --shared.ip_packets;
        shared.output.erase(selected);
        shared.schedule_locked();
        return 1;
    } catch (...) { return -1; }
}
extern "C" size_t usque_ovpn_event_size(void) { return sizeof(usque_ovpn_event); }

#ifdef USQUE_INTEROP_TEST
// A cancellation can arrive while the core is still setting up its reactor.
// Exercise the same stop scope as ClientState without relying on a clock tick.
extern "C" int usque_test_stop_during_setup() {
    try {
        for (bool early : {true, false}) {
            usque_ovpn_session session("192.0.2.1", 1194, [](void *) {}, nullptr);
            openvpn_io::io_context io;
            int calls = 0;
            if (early) usque_ovpn_stop(&session);
            AsioStopScope scope(io, session.client.get_async_stop(), [&]() { ++calls; });
            if (early) {
                io.poll();
                if (calls != 1) return 0;
                io.restart();
            }
            usque_ovpn_stop(&session);
            usque_ovpn_stop(&session);
            io.poll();
            if (calls != 1) return 0;
        }
        return 1;
    } catch (...) { return 0; }
}

// Finished, worker-free output fixture: packet readers can close while the
// lifecycle reader still has the terminal authentication result to consume.
extern "C" usque_ovpn_session *usque_test_finished_outputs(usque_ovpn_notify notify,
                                                           void *context, int auth_failure) {
    try {
        auto session = std::make_unique<usque_ovpn_session>("192.0.2.1", 1194, notify, context);
        if (auth_failure) {
            Message message;
            message.event.kind = STATE;
            message.event.code = 1;
            const std::string name = "AUTH_FAILED";
            message.bytes.assign(name.begin(), name.end());
            if (!session->shared.emit(std::move(message))) return nullptr;
        }
        session->shared.finished.store(true);
        return session.release();
    } catch (...) { return nullptr; }
}

// Exercise capacity wakeups without timing the protocol worker or opening I/O.
extern "C" int usque_test_input_capacity_wakeup(void) {
    size_t notifications = 0;
    Shared shared("192.0.2.1", 1194, [](void *context) {
        ++*static_cast<size_t *>(context);
    }, &notifications);
    shared.generation = 2;
    for (size_t i = 0; i < MAX_PACKETS; ++i)
        shared.input.push_back({RECEIVE_TRANSPORT, 1, {}});
    shared.input_transport_packets = MAX_PACKETS;
    shared.scheduled = true;
    shared.drain();
    if (!shared.input.empty() || notifications != 1 || shared.scheduled) return 0;
    shared.input.push_back({RECEIVE_TRANSPORT, 1, {}});
    shared.input.push_back({SEND_IP, 2, {}});
    shared.input_transport_packets = 1;
    shared.input_ip_packets = 1;
    // SEND_IP backpressure engages at MAX_TRANSPORT_PACKETS queued
    // transport packets, not at half the output queue.
    shared.transport_packets = MAX_TRANSPORT_PACKETS;
    shared.scheduled = true;
    shared.drain();
    return shared.input.size() == 1 && notifications == 2 && !shared.scheduled;
}

// Exercise timer floors without a protocol worker. Returns the rewritten
// length, or -1 when the output buffer is too small.
extern "C" int usque_test_rewrite_timers(const uint8_t *config, size_t length,
                                         uint8_t *out, size_t capacity,
                                         int *conn_timeout) {
    try {
        if (!config || !out || !conn_timeout) return -1;
        const std::string rewritten = rewrite_profile_timers(
            std::string(reinterpret_cast<const char *>(config), length), *conn_timeout);
        if (rewritten.size() > capacity) return -1;
        std::memcpy(out, rewritten.data(), rewritten.size());
        return static_cast<int>(rewritten.size());
    } catch (...) { return -1; }
}
#endif
