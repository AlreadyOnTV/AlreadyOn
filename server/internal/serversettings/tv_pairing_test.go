package serversettings

import (
	"net/netip"
	"testing"
)

// A syntactically valid prefix from a damaged backup may still be unsafe.
func TestRestrictedPairingRejectsCorruptStoredList(t *testing.T) {
	settings := Settings{TVPairingNetworkMode: TVPairingAllowlist}
	peer := netip.MustParseAddr("192.168.50.20")
	for _, invalid := range []string{"0.0.0.0/0", "::/0", "127.0.0.0/8", "192.168.0.0/15"} {
		settings.TVPairingAllowedSubnets = []netip.Prefix{
			netip.MustParsePrefix("192.168.50.0/24"), netip.MustParsePrefix(invalid),
		}
		if settings.AllowsTVPairingPeer(peer) {
			t.Fatalf("allowed pairing with corrupt prefix %s", invalid)
		}
	}
}
