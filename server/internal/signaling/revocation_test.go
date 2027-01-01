package signaling

import (
	"context"
	"crypto/ed25519"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/cellbridge/server/internal/pb"
	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/cellbridge/server/internal/store"
	"github.com/gorilla/websocket"
)

const testRevocationInterval = 30 * time.Millisecond

// revocationRig runs a hub plus /api/v1/enroll. cli is a second handle on the same database, standing in for the
// separate `cellbridge-server devices revoke` process.
type revocationRig struct {
	hub    *Hub
	cli    *store.Store
	srv    *httptest.Server
	bundle *MTLSBundle
}

func newRevocationRig(t *testing.T, bundle *MTLSBundle, mtls bool, cluster ClusterConfig) *revocationRig {
	t.Helper()
	dbPath := filepath.Join(t.TempDir(), "hub.sqlite")
	st, err := store.Open(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	cli, err := store.Open(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = cli.Close() })

	pub, _ := base64.StdEncoding.DecodeString(bundle.IOSPublicKeyB64)
	priv, _ := base64.StdEncoding.DecodeString(bundle.IOSPrivateKeyB64)
	hub := NewHub(HubConfig{
		Store:              st,
		Cluster:            cluster,
		RevocationInterval: testRevocationInterval,
		Auth: AuthConfig{
			RequireAndroidMTLS: mtls,
			AndroidSharedToken: "shared-secret",
			IOSPublicKey:       ed25519.PublicKey(pub),
		},
	})
	t.Cleanup(hub.Close)

	enrollCfg := EnrollConfig{
		Store:               st,
		IOSPrivateKey:       ed25519.PrivateKey(priv),
		AndroidTokenSecret:  "shared-secret",
		AndroidMTLSOptional: !mtls,
		CAPEM:               bundle.CAPEM,
		CAKeyPEM:            bundle.CAKeyPEM,
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/ws", hub.ServeWS)
	mux.HandleFunc("/ws/peer", hub.ServePeerWS)
	mux.HandleFunc("/api/v1/enroll", NewEnrollHandler(enrollCfg))
	srv := httptest.NewUnstartedServer(mux)
	srv.TLS, err = BuildServerTLSConfig(bundle.ServerCertPEM, bundle.ServerKeyPEM, bundle.CAPEM, false)
	if err != nil {
		t.Fatal(err)
	}
	srv.StartTLS()
	t.Cleanup(srv.Close)
	return &revocationRig{hub: hub, cli: cli, srv: srv, bundle: bundle}
}

func newTestBundle(t *testing.T) *MTLSBundle {
	t.Helper()
	bundle, err := GenerateSecurityBundle([]string{"127.0.0.1"})
	if err != nil {
		t.Fatal(err)
	}
	return bundle
}

func (r *revocationRig) tlsConfig(t *testing.T, creds map[string]string) *tls.Config {
	t.Helper()
	pool := x509.NewCertPool()
	pool.AppendCertsFromPEM(r.bundle.CAPEM)
	cfg := &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS13}
	if creds["client_cert_pem"] != "" {
		pair, err := tls.X509KeyPair([]byte(creds["client_cert_pem"]), []byte(creds["client_key_pem"]))
		if err != nil {
			t.Fatal(err)
		}
		cfg.Certificates = []tls.Certificate{pair}
	}
	return cfg
}

func (r *revocationRig) enroll(t *testing.T, role, deviceID string) map[string]string {
	t.Helper()
	code, _ := GenerateEnrollmentCode()
	if err := r.cli.CreateEnrollmentToken(context.Background(), code, "t", time.Hour); err != nil {
		t.Fatal(err)
	}
	body, _ := json.Marshal(EnrollRequest{Code: code, Role: role, DeviceID: deviceID})
	client := &http.Client{Transport: &http.Transport{TLSClientConfig: r.tlsConfig(t, nil)}}
	defer client.CloseIdleConnections()
	resp, err := client.Post(r.srv.URL+"/api/v1/enroll", "application/json", strings.NewReader(string(body)))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	out := map[string]string{}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("enroll %s/%s: status=%d err=%v", role, deviceID, resp.StatusCode, err)
	}
	return out
}

// dial returns the connection, or the HTTP status that refused it.
func (r *revocationRig) dial(t *testing.T, role, deviceID, bearer string, creds map[string]string) (*websocket.Conn, int) {
	t.Helper()
	dialer := websocket.Dialer{TLSClientConfig: r.tlsConfig(t, creds)}
	hdr := http.Header{}
	if bearer != "" {
		hdr.Set("Authorization", "Bearer "+bearer)
	}
	ws, resp, err := dialer.Dial("wss"+strings.TrimPrefix(r.srv.URL, "https")+"/ws?role="+role+"&device_id="+deviceID, hdr)
	if err != nil {
		if resp == nil {
			t.Fatalf("dial %s/%s: %v", role, deviceID, err)
		}
		return nil, resp.StatusCode
	}
	t.Cleanup(func() { _ = ws.Close() })
	return ws, http.StatusSwitchingProtocols
}

func (r *revocationRig) revoke(t *testing.T, deviceID string) {
	t.Helper()
	if ok, err := r.cli.RevokeDevice(context.Background(), deviceID); err != nil || !ok {
		t.Fatalf("RevokeDevice(%s) ok=%v err=%v", deviceID, ok, err)
	}
}

// expectClosed drains ws until the server closes it; a read timeout means the session outlived its revocation.
func expectClosed(t *testing.T, ws *websocket.Conn) {
	t.Helper()
	_ = ws.SetReadDeadline(time.Now().Add(3 * time.Second))
	for {
		if _, _, err := ws.ReadMessage(); err != nil {
			if strings.Contains(err.Error(), "timeout") {
				t.Fatal("revoked session was not disconnected")
			}
			return
		}
	}
}

// readUntil skips unrelated frames (snapshots, alerts) until one of the wanted type arrives.
func readUntil(t *testing.T, ws *websocket.Conn, envType string) *bridgev1.Envelope {
	t.Helper()
	for {
		if env := readEnv(t, ws, pb.WireFormatProtobuf); env.Type == envType {
			return env
		}
	}
}

func waitFor(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(4 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func TestRevokedAndroidCannotReturnUnderMTLS(t *testing.T) {
	r := newRevocationRig(t, newTestBundle(t), true, ClusterConfig{})
	creds := r.enroll(t, "android", "old-phone")
	if creds["bearer_token"] != "" || creds["client_cert_pem"] == "" {
		t.Fatal("mTLS enrollment must hand out a client cert and no bearer token")
	}
	ws, status := r.dial(t, "android", "old-phone", "", creds)
	if ws == nil {
		t.Fatalf("enrolled phone refused: %d", status)
	}

	r.revoke(t, "old-phone")
	expectClosed(t, ws)

	if ws, status := r.dial(t, "android", "new-name", "", creds); ws != nil || status != http.StatusForbidden {
		t.Fatalf("revoked cert under a new device_id: status=%d", status)
	}
	// The original bypass: drop the cert, keep the shared token from an older pairing, pick a fresh device_id.
	if ws, status := r.dial(t, "android", "new-name", "shared-secret", nil); ws != nil || status != http.StatusUnauthorized {
		t.Fatalf("shared token without a cert: status=%d", status)
	}
}

func TestRevokedAndroidDeviceTokenWithoutMTLS(t *testing.T) {
	r := newRevocationRig(t, newTestBundle(t), false, ClusterConfig{})
	token := r.enroll(t, "android", "old-phone")["bearer_token"]
	other := r.enroll(t, "android", "other-phone")["bearer_token"]
	if token == "" || token == "shared-secret" || token == other {
		t.Fatal("each phone must get its own token, never the shared secret")
	}
	forged := strings.Replace(token, "old-phone", "new-name", 1)
	if ws, status := r.dial(t, "android", "new-name", forged, nil); ws != nil || status != http.StatusUnauthorized {
		t.Fatalf("token re-labelled for another device: status=%d", status)
	}
	ws, _ := r.dial(t, "android", "old-phone", token, nil)
	otherWS, _ := r.dial(t, "android", "other-phone", other, nil)
	if ws == nil || otherWS == nil {
		t.Fatal("enrolled phones must connect")
	}

	r.revoke(t, "old-phone")
	expectClosed(t, ws)
	if ws, status := r.dial(t, "android", "new-name", token, nil); ws != nil || status != http.StatusForbidden {
		t.Fatalf("revoked token under a new device_id: status=%d", status)
	}
	if got := r.hub.RuntimeStatus()["android_peers"]; got != 1 {
		t.Fatalf("unrelated phone must stay connected, android_peers=%v", got)
	}

	renewed := r.enroll(t, "android", "old-phone")["bearer_token"]
	if ws, status := r.dial(t, "android", "old-phone", renewed, nil); ws == nil {
		t.Fatalf("re-enrolled phone refused: %d", status)
	}
	if ws, status := r.dial(t, "android", "old-phone", token, nil); ws != nil || status != http.StatusForbidden {
		t.Fatalf("old token must stay blocked after re-enrollment: status=%d", status)
	}
}

func TestRevocationEndsActiveCall(t *testing.T) {
	for _, victim := range []string{"gateway-1", "iphone-1"} {
		t.Run(victim, func(t *testing.T) {
			r := newRevocationRig(t, newTestBundle(t), true, ClusterConfig{})
			android, _ := r.dial(t, "android", "gateway-1", "", r.enroll(t, "android", "gateway-1"))
			ios, _ := r.dial(t, "ios", "iphone-1", r.enroll(t, "ios", "iphone-1")["ios_jwt"], nil)
			if android == nil || ios == nil {
				t.Fatal("enrolled devices must connect")
			}
			writeEnv(t, ios, &bridgev1.Envelope{Type: "call.dial", Payload: &bridgev1.Envelope_CallDial{
				CallDial: &bridgev1.CallDial{CallId: "c1", SubId: 1, CalleeNumber: "10086"},
			}}, pb.WireFormatProtobuf)
			readUntil(t, android, "call.dial")
			writeEnv(t, android, &bridgev1.Envelope{Type: "call.state_changed", Payload: &bridgev1.Envelope_CallStateChanged{
				CallStateChanged: &bridgev1.CallStateChanged{CallId: "c1", State: bridgev1.CallState_CALL_STATE_ACTIVE},
			}}, pb.WireFormatProtobuf)
			readUntil(t, ios, "call.state_changed")

			revoked, survivor := android, ios
			if victim == "iphone-1" {
				revoked, survivor = ios, android
			}
			r.revoke(t, victim)
			if got := readUntil(t, survivor, "call.hangup").GetCallHangup(); got.GetCallId() != "c1" {
				t.Fatalf("unexpected hangup %+v", got)
			}
			expectClosed(t, revoked)
			if got := r.hub.RuntimeStatus()["active_calls"]; got != 0 {
				t.Fatalf("active_calls=%v after revoking %s", got, victim)
			}
		})
	}
}

func TestRevocationReachesDeviceOnPeerNode(t *testing.T) {
	bundle := newTestBundle(t)
	peerCfg := func(id, url string) ClusterConfig {
		cert, key, err := MintClusterPeerCert(bundle.CAPEM, bundle.CAKeyPEM, id)
		if err != nil {
			t.Fatal(err)
		}
		return ClusterConfig{NodeID: id, Region: id, PeerURL: url, CAPEM: bundle.CAPEM, PeerCertPEM: cert, PeerKeyPEM: key}
	}
	global := newRevocationRig(t, bundle, true, peerCfg("global", ""))
	cn := newRevocationRig(t, bundle, true, peerCfg("cn", "wss"+strings.TrimPrefix(global.srv.URL, "https")+"/ws/peer"))
	waitFor(t, "peer trunk", func() bool { return cn.hub.isPeerConnected() && global.hub.isPeerConnected() })

	// Enrolled and revoked on cn, but connected to global.
	creds := cn.enroll(t, "android", "roaming-phone")
	ws, status := global.dial(t, "android", "roaming-phone", "", creds)
	if ws == nil {
		t.Fatalf("phone refused on peer node: %d", status)
	}
	cn.revoke(t, "roaming-phone")
	expectClosed(t, ws)
	if ws, status := global.dial(t, "android", "roaming-phone", "", creds); ws != nil || status != http.StatusForbidden {
		t.Fatalf("revoked phone on peer node: status=%d", status)
	}
}
