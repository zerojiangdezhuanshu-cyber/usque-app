# Mono front-proxy cores

Mono bundles two unmodified upstream proxy cores as sidecar executables for
the optional front-proxy mode (local -> airport node -> WARP). They only
provide a local SOCKS inbound; the WARP tunnel keeps the TUN/system routing.

- sing-box v1.14.10 — https://github.com/SagerNet/sing-box — GPL-3.0-or-later.
  Full license text: LICENSE-sing-box.txt (Windows) / assets/licenses/sing-box.txt (Android).
  Distributing Mono with sing-box means the combined distribution must comply
  with GPL-3.0: source must be available under GPL terms.
- Xray-core v26.11.9 — https://github.com/XTLS/Xray-core — MPL-2.0.
  Full license text: LICENSE-xray.txt (Windows) / assets/licenses/xray.txt (Android).
  MPL-2.0 requires keeping notices and source availability for Xray files.

Binaries are downloaded from the official GitHub releases at build time
(pinned versions in .github/workflows/build.yml); no core source is vendored.
