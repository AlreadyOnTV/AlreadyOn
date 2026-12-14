package httpapi

import (
	"encoding/json"
	"net/http"
	"net/netip"
	"reflect"
	"testing"
)

func TestServerSettings_DefaultsThenPartialUpdate(t *testing.T) {
	router := NewRouter(t.TempDir(), t.TempDir(), openTestDB(t))

	rec := doJSON(t, router, http.MethodGet, "/api/settings/server", "")
	var s serverSettingsResponse
	json.Unmarshal(rec.Body.Bytes(), &s)
	want := serverSettingsResponse{
		ServerName: "AlreadyOn", Transcoding: "software", TLSMode: "self-signed", ACMEProvider: "letsencrypt", DDNSProvider: "none",
		TVPairingNetworkMode: "private", TVPairingAllowedSubnets: []netip.Prefix{},
	}
	if rec.Code != http.StatusOK || !reflect.DeepEqual(s, want) {
		t.Fatalf("defaults = %d %+v, want %+v", rec.Code, s, want)
	}

	rec = doJSON(t, router, http.MethodPut, "/api/settings/server", `{"tlsMode":"acme","acmeDomain":"tv.example.com"}`)
	json.Unmarshal(rec.Body.Bytes(), &s)
	if rec.Code != http.StatusOK || s.TLSMode != "acme" || s.ACMEDomain != "tv.example.com" || s.Transcoding != "software" {
		t.Fatalf("after partial PUT = %d %+v", rec.Code, s)
	}

	rec = doJSON(t, router, http.MethodGet, "/api/settings/server", "")
	var again serverSettingsResponse
	json.Unmarshal(rec.Body.Bytes(), &again)
	if !reflect.DeepEqual(again, s) {
		t.Errorf("GET after PUT = %+v, want the saved %+v", again, s)
	}
}

func TestServerSettings_TVPairingNetworks(t *testing.T) {
	router := NewRouter(t.TempDir(), t.TempDir(), openTestDB(t))
	put := func(body string, want int) serverSettingsResponse {
		t.Helper()
		rec := doJSON(t, router, http.MethodPut, "/api/settings/server", body)
		if rec.Code != want {
			t.Fatalf("%s: status = %d, want %d: %s", body, rec.Code, want, rec.Body.String())
		}
		var settings serverSettingsResponse
		if want == http.StatusOK {
			if err := json.Unmarshal(rec.Body.Bytes(), &settings); err != nil {
				t.Fatal(err)
			}
		}
		return settings
	}
	for _, body := range []string{
		`{"tvPairingNetworkMode":"allowlist"}`,
		`{"tvPairingNetworkMode":"public"}`,
		`{"tvPairingNetworkMode":null}`,
		`{"tvPairingAllowedSubnets":null}`,
		`{"tvPairingAllowedSubnets":[null]}`,
		`{"tvPairingAllowedSubnets":["192.168.50.0"]}`,
		`{"tvPairingAllowedSubnets":["8.8.8.0/24"]}`,
		`{"tvPairingAllowedSubnets":["192.168.50.42/15"]}`,
		`{"tvPairingAllowedSubnets":["172.16.0.0/11"]}`,
		`{"tvPairingAllowedSubnets":["127.0.0.0/8"]}`,
		`{"tvPairingAllowedSubnets":["100.64.0.0/10"]}`,
		`{"tvPairingAllowedSubnets":["169.254.0.0/16"]}`,
		`{"tvPairingAllowedSubnets":["fc00::/6"]}`,
		`{"tvPairingAllowedSubnets":["::ffff:192.168.50.0/120"]}`,
	} {
		put(body, http.StatusBadRequest)
	}
	staged := put(`{"tvPairingAllowedSubnets":[" 192.168.50.37/24 ","192.168.60.28/24","192.168.50.0/24","FD12::99/64"]}`, http.StatusOK)
	want := []netip.Prefix{netip.MustParsePrefix("192.168.50.0/24"), netip.MustParsePrefix("192.168.60.0/24"), netip.MustParsePrefix("fd12::/64")}
	if staged.TVPairingNetworkMode != "private" || !reflect.DeepEqual(staged.TVPairingAllowedSubnets, want) {
		t.Fatalf("unexpected staged TV networks: %+v", staged)
	}
	allowlist := put(`{"tvPairingNetworkMode":"allowlist"}`, http.StatusOK)
	if allowlist.TVPairingNetworkMode != "allowlist" || !reflect.DeepEqual(allowlist.TVPairingAllowedSubnets, want) {
		t.Fatalf("mode update lost the subnet list: %+v", allowlist)
	}
	put(`{"serverName":"Should not be saved","tvPairingAllowedSubnets":[]}`, http.StatusBadRequest)
	var current serverSettingsResponse
	response := doJSON(t, router, http.MethodGet, "/api/settings/server", "")
	if err := json.Unmarshal(response.Body.Bytes(), &current); err != nil || !reflect.DeepEqual(current, allowlist) {
		t.Fatalf("invalid update changed settings: %+v, %v", current, err)
	}
	private := put(`{"tvPairingNetworkMode":"private","tvPairingAllowedSubnets":[]}`, http.StatusOK)
	if private.TVPairingNetworkMode != "private" || private.TVPairingAllowedSubnets == nil || len(private.TVPairingAllowedSubnets) != 0 {
		t.Fatalf("private mode should allow clearing the subnet list: %+v", private)
	}
}

func TestServerSettings_RejectsInvalidValues(t *testing.T) {
	router := NewRouter(t.TempDir(), t.TempDir(), openTestDB(t))
	for _, body := range []string{
		`{"serverName":"   "}`,
		`{"serverName":"bad\nname"}`,
		`{"transcoding":"quantum"}`,
		`{"tlsMode":"none"}`,
		`{"acmeProvider":"nobody"}`,
		`{"acmeDomain":"not a host"}`,
		`{"acmeDomain":"-bad.example.com"}`,
		`{"ddnsProvider":"godaddy"}`,
		`{"hardwareDecoding":true}`, // needs a hardware encoder first
		`{"ddnsApiToken":"secret"}`, // credentials are not stored here
		`nope`,
	} {
		if rec := doJSON(t, router, http.MethodPut, "/api/settings/server", body); rec.Code != http.StatusBadRequest {
			t.Errorf("%s: status = %d, want 400", body, rec.Code)
		}
	}
	rec := doJSON(t, router, http.MethodGet, "/api/settings/server", "")
	var s serverSettingsResponse
	json.Unmarshal(rec.Body.Bytes(), &s)
	if s.Transcoding != "software" || s.TLSMode != "self-signed" {
		t.Errorf("a rejected PUT changed the settings: %+v", s)
	}
}

func TestServerSettings_HardwareDecodingNeedsAHardwareEncoder(t *testing.T) {
	router := NewRouter(t.TempDir(), t.TempDir(), openTestDB(t))
	get := func() serverSettingsResponse {
		var s serverSettingsResponse
		json.Unmarshal(doJSON(t, router, http.MethodGet, "/api/settings/server", "").Body.Bytes(), &s)
		return s
	}
	if rec := doJSON(t, router, http.MethodPut, "/api/settings/server", `{"hardwareDecoding":true}`); rec.Code != http.StatusBadRequest {
		t.Fatalf("decoding with a software encoder: %d, want 400", rec.Code)
	}
	if rec := doJSON(t, router, http.MethodPut, "/api/settings/server", `{"transcoding":"intel","hardwareDecoding":true}`); rec.Code != http.StatusOK {
		t.Fatalf("both together: %d %s", rec.Code, rec.Body.String())
	}
	if s := get(); s.Transcoding != "intel" || !s.HardwareDecoding {
		t.Fatalf("not saved: %+v", s)
	}
	// Hardware to hardware keeps decoding; software turns it off.
	doJSON(t, router, http.MethodPut, "/api/settings/server", `{"transcoding":"amd-vaapi"}`)
	if s := get(); !s.HardwareDecoding {
		t.Errorf("hardware to hardware should keep decoding: %+v", s)
	}
	doJSON(t, router, http.MethodPut, "/api/settings/server", `{"transcoding":"software"}`)
	if s := get(); s.HardwareDecoding || s.Transcoding != "software" {
		t.Errorf("software should turn decoding off: %+v", s)
	}
	if rec := doJSON(t, router, http.MethodPut, "/api/settings/server", `{"transcoding":"software","hardwareDecoding":true}`); rec.Code != http.StatusBadRequest {
		t.Errorf("asking for both software and decoding: %d, want 400", rec.Code)
	}
	// The web page sends every field back on Save.
	full := `{"transcoding":"intel","tlsMode":"self-signed","acmeProvider":"letsencrypt","acmeDomain":"","ddnsProvider":"none","hardwareDecoding":true}`
	if rec := doJSON(t, router, http.MethodPut, "/api/settings/server", full); rec.Code != http.StatusOK {
		t.Errorf("full-body save: %d %s", rec.Code, rec.Body.String())
	}
}
