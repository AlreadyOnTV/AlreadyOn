package serversettings

import (
	"errors"
	"net/netip"
	"strings"
)

const (
	TVPairingPrivate   = "private"
	TVPairingAllowlist = "allowlist"
)

var (
	ErrInvalidTVPairingNetworkMode = errors.New("tvPairingNetworkMode must be private or allowlist")
	ErrInvalidTVPairingSubnet      = errors.New("TV pairing subnets must be private IPv4 or IPv6 unique-local CIDRs")
	ErrEmptyTVPairingAllowlist     = errors.New("Add at least one trusted subnet to restrict TV pairing")
)

var privateNetworks = [...]netip.Prefix{
	netip.MustParsePrefix("10.0.0.0/8"),
	netip.MustParsePrefix("172.16.0.0/12"),
	netip.MustParsePrefix("192.168.0.0/16"),
	netip.MustParsePrefix("fc00::/7"),
}

func (s *Settings) updateTVPairingNetworks(u Update) error {
	if u.TVPairingNetworkMode != nil {
		switch *u.TVPairingNetworkMode {
		case TVPairingPrivate, TVPairingAllowlist:
			s.TVPairingNetworkMode = *u.TVPairingNetworkMode
		default:
			return ErrInvalidTVPairingNetworkMode
		}
	}
	if u.TVPairingAllowedSubnets != nil {
		s.TVPairingAllowedSubnets = make([]netip.Prefix, 0, len(u.TVPairingAllowedSubnets))
		seen := make(map[netip.Prefix]bool, len(u.TVPairingAllowedSubnets))
		for _, subnet := range u.TVPairingAllowedSubnets {
			prefix, err := netip.ParsePrefix(strings.TrimSpace(subnet))
			if err != nil || !isTVPairingPrivatePrefix(prefix) {
				return ErrInvalidTVPairingSubnet
			}
			prefix = prefix.Masked()
			if !seen[prefix] {
				seen[prefix] = true
				s.TVPairingAllowedSubnets = append(s.TVPairingAllowedSubnets, prefix)
			}
		}
	}
	if s.TVPairingNetworkMode == TVPairingAllowlist && len(s.TVPairingAllowedSubnets) == 0 {
		return ErrEmptyTVPairingAllowlist
	}
	return nil
}

func isTVPairingPrivatePrefix(prefix netip.Prefix) bool {
	// The whole prefix must fit inside a private block. A private host address
	// with a shorter prefix could also include public addresses.
	for _, network := range privateNetworks {
		if prefix.Bits() >= network.Bits() && network.Contains(prefix.Addr()) {
			return true
		}
	}
	return false
}

// AllowsTVPairingPeer applies the configured policy after the direct HTTPS LAN check.
func (s Settings) AllowsTVPairingPeer(peer netip.Addr) bool {
	switch s.TVPairingNetworkMode {
	case TVPairingPrivate:
		return true
	case TVPairingAllowlist:
		// Check the entire persisted list even after a match. An invalid
		// restored prefix must never silently widen the owner's policy.
		allowed := false
		for _, prefix := range s.TVPairingAllowedSubnets {
			if !isTVPairingPrivatePrefix(prefix) {
				return false
			}
			allowed = allowed || prefix.Contains(peer)
		}
		return allowed
	}
	return false
}
