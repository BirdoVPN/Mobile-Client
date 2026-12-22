"""cut.py <iosApp folder> <out.swift>: the lines that set up the app's three TLS clients, word for word, as functions.

Fails if a line it starts or ends at is not there exactly once, so a changed source cannot give an old answer.
"""
import sys
from pathlib import Path

root, out = Path(sys.argv[1]), Path(sys.argv[2])


def cut(path, first, after):
    lines = (root / path).read_text(encoding="utf-8").split("\n")
    start = [i for i, line in enumerate(lines) if line.strip() == first]
    assert len(start) == 1, (path, first, len(start))
    end = next(i for i in range(start[0], len(lines)) if lines[i].strip().startswith(after))
    print(f"{path}:{start[0] + 1}-{end}")
    return "\n".join(lines[start[0]:end])


def once(path, text):
    assert (root / path).read_text(encoding="utf-8").count(text) == 1, (path, text)


api, provider, beat = "iosApp/Services/APIClient.swift", "PacketTunnel/PacketTunnelProvider.swift", "PacketTunnel/TunnelHeartbeatTransport.swift"
ephemeral = "let config = URLSessionConfiguration.ephemeral"
once(api, "self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)")
once(provider, "return URLSession(configuration: config,")
once(beat, "let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())")
out.write_text(f"""import Foundation
import Network
import Security

private let kBirdoClientVersion = "0.0.0"

/// The app's API client. Its delegate only judges the certificate, which no answer here ever brings.
func appConfiguration() -> URLSessionConfiguration {{
{cut(api, ephemeral, "let delegate = PinningDelegate()")}
        return config
}}

/// The extension's request outside the tunnel.
func extensionConfiguration() -> URLSessionConfiguration {{
{cut(provider, ephemeral, "return URLSession(configuration: config,")}
        return config
}}

/// The extension's heartbeat from iOS 18 / macOS 15 on, without the tunnel's interface.
func heartbeatParameters(host: String) -> NWParameters {{
{cut(beat, "let tls = NWProtocolTLS.Options()", "// A verify block REPLACES the default evaluation;")}
        return NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
}}
""", encoding="utf-8", newline="\n")
