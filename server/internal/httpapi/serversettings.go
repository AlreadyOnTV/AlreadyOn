package httpapi

import (
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"net/netip"

	"github.com/alreadyonapp/alreadyon/server/internal/serversettings"
)

type serverSettingsResponse struct {
	ServerName              string         `json:"serverName"`
	Transcoding             string         `json:"transcoding"`
	TLSMode                 string         `json:"tlsMode"`
	ACMEProvider            string         `json:"acmeProvider"`
	ACMEDomain              string         `json:"acmeDomain"`
	DDNSProvider            string         `json:"ddnsProvider"`
	HardwareDecoding        bool           `json:"hardwareDecoding"`
	TVPairingNetworkMode    string         `json:"tvPairingNetworkMode"`
	TVPairingAllowedSubnets []netip.Prefix `json:"tvPairingAllowedSubnets"`
}

func toServerSettingsResponse(s serversettings.Settings) serverSettingsResponse {
	return serverSettingsResponse{
		ServerName: s.ServerName, Transcoding: s.Transcoding, TLSMode: s.TLSMode, ACMEProvider: s.ACMEProvider,
		ACMEDomain: s.ACMEDomain, DDNSProvider: s.DDNSProvider, HardwareDecoding: s.HardwareDecoding,
		TVPairingNetworkMode: s.TVPairingNetworkMode, TVPairingAllowedSubnets: s.TVPairingAllowedSubnets,
	}
}

func handleGetServerSettings(db *sql.DB) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		s, err := serversettings.Get(r.Context(), db)
		if err != nil {
			writeJSONError(w, http.StatusInternalServerError, "internal error")
			return
		}
		writeJSON(w, http.StatusOK, toServerSettingsResponse(s))
	}
}

// handlePutServerSettings applies the fields present in the body and
// leaves the rest alone.
// onEncodingChange runs after the encoder or hardware decoding choice changed.
func handlePutServerSettings(db *sql.DB, onEncodingChange func()) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			ServerName              *string         `json:"serverName"`
			Transcoding             *string         `json:"transcoding"`
			TLSMode                 *string         `json:"tlsMode"`
			ACMEProvider            *string         `json:"acmeProvider"`
			ACMEDomain              *string         `json:"acmeDomain"`
			DDNSProvider            *string         `json:"ddnsProvider"`
			HardwareDecoding        *bool           `json:"hardwareDecoding"`
			TVPairingNetworkMode    json.RawMessage `json:"tvPairingNetworkMode"`
			TVPairingAllowedSubnets json.RawMessage `json:"tvPairingAllowedSubnets"`
		}
		if !decodeStrict(w, r, &body) {
			return
		}
		update := serversettings.Update{
			ServerName: body.ServerName, Transcoding: body.Transcoding, TLSMode: body.TLSMode, ACMEProvider: body.ACMEProvider,
			ACMEDomain: body.ACMEDomain, DDNSProvider: body.DDNSProvider, HardwareDecoding: body.HardwareDecoding,
		}
		if body.TVPairingNetworkMode != nil {
			if err := json.Unmarshal(body.TVPairingNetworkMode, &update.TVPairingNetworkMode); err != nil || update.TVPairingNetworkMode == nil {
				writeJSONError(w, http.StatusBadRequest, serversettings.ErrInvalidTVPairingNetworkMode.Error())
				return
			}
		}
		if body.TVPairingAllowedSubnets != nil {
			if err := json.Unmarshal(body.TVPairingAllowedSubnets, &update.TVPairingAllowedSubnets); err != nil || update.TVPairingAllowedSubnets == nil {
				writeJSONError(w, http.StatusBadRequest, serversettings.ErrInvalidTVPairingSubnet.Error())
				return
			}
		}
		before, _ := serversettings.Get(r.Context(), db)
		s, err := serversettings.Save(r.Context(), db, update)
		switch {
		case err == nil:
			if onEncodingChange != nil && (s.Transcoding != before.Transcoding || s.HardwareDecoding != before.HardwareDecoding) {
				onEncodingChange()
			}
			writeJSON(w, http.StatusOK, toServerSettingsResponse(s))
		case errors.Is(err, serversettings.ErrInvalidServerName), errors.Is(err, serversettings.ErrInvalidTranscoding), errors.Is(err, serversettings.ErrInvalidTLSMode),
			errors.Is(err, serversettings.ErrInvalidACME), errors.Is(err, serversettings.ErrInvalidDomain),
			errors.Is(err, serversettings.ErrInvalidDDNS), errors.Is(err, serversettings.ErrDecodeNeedsEncode),
			errors.Is(err, serversettings.ErrInvalidTVPairingNetworkMode), errors.Is(err, serversettings.ErrInvalidTVPairingSubnet),
			errors.Is(err, serversettings.ErrEmptyTVPairingAllowlist):
			writeJSONError(w, http.StatusBadRequest, err.Error())
		default:
			writeJSONError(w, http.StatusInternalServerError, "internal error")
		}
	}
}
