package main

import (
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestResolveAndroidMTLS(t *testing.T) {
	for _, tc := range []struct {
		name                                 string
		explicit, requested, available, want bool
	}{
		{"enforced by default when TLS and a client CA exist", false, false, true, true},
		{"off by default on plain WS inside a VPN", false, false, false, false},
		{"operator can opt out", true, false, true, false},
		{"operator can force it", true, true, false, true},
	} {
		if got := resolveAndroidMTLS(tc.explicit, tc.requested, tc.available); got != tc.want {
			t.Errorf("%s: got %v, want %v", tc.name, got, tc.want)
		}
	}
}

func TestResolvePeerQUICListen(t *testing.T) {
	for _, tc := range []struct {
		name, requested, turn, rtc string
		minPort, maxPort           int
		want                       string
		warn, fail                 bool
	}{
		{"implicit", "", ":3478", ":3479", 49152, 49252, "0.0.0.0:3480", false, false},
		{"off", "off", ":3478", ":3479", 49152, 49252, "", false, false},
		{"off with existing port", " OFF ", ":3480", ":3479", 49152, 49252, "", false, false},
		{"custom", "127.0.0.1:3490", ":3478", ":3480", 49152, 49252, "127.0.0.1:3490", false, false},
		{"implicit TURN conflict", "", ":3480", ":3479", 49152, 49252, "", true, false},
		{"implicit ICE conflict", "", ":3478", ":3480", 49152, 49252, "", true, false},
		{"implicit relay conflict", "", ":3478", ":3479", 3480, 3500, "", true, false},
		{"explicit default conflict", "0.0.0.0:3480", ":3478", ":3480", 49152, 49252, "", false, true},
		{"explicit relay conflict", ":3490", ":3478", ":3479", 3480, 3500, "", false, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var logs strings.Builder
			log := slog.New(slog.NewTextHandler(&logs, nil))
			got, err := resolvePeerQUICListen(log, tc.requested, tc.turn, tc.rtc, tc.minPort, tc.maxPort)
			if got != tc.want || (err != nil) != tc.fail || strings.Contains(logs.String(), "WARN") != tc.warn {
				t.Errorf("listen=%q err=%v log=%q, want %q fail=%t warn=%t", got, err, logs.String(), tc.want, tc.fail, tc.warn)
			}
		})
	}
}

func TestPeerQUICListen(t *testing.T) {
	for _, tc := range []struct {
		name, listen, turn, rtc string
		minPort, maxPort        int
		wantErr                 string
	}{
		{"disabled", "", ":3478", ":3479", 49152, 49252, ""},
		{"separate socket", "0.0.0.0:3480", ":3478", ":3479", 49152, 49252, ""},
		{"test ports", "127.0.0.1:0", ":0", ":0", 49152, 49252, ""},
		{"custom relay pool", ":49152", ":3478", ":3479", 50000, 50010, ""},
		{"missing port", "127.0.0.1", "", "", 0, 0, "--peer-quic-listen"},
		{"empty port", "127.0.0.1:", "", "", 0, 0, "--peer-quic-listen"},
		{"named port", ":domain", "", "", 0, 0, "--peer-quic-listen"},
		{"negative port", ":-1", "", "", 0, 0, "--peer-quic-listen"},
		{"port overflow", ":65536", "", "", 0, 0, "--peer-quic-listen"},
		{"IPv6", "[::1]:3480", "", "", 0, 0, "--peer-quic-listen"},
		{"IPv6 wildcard", "[::]:3480", "", "", 0, 0, "--peer-quic-listen"},
		{"default TURN listener", ":3478", "", "", 0, 0, "--turn-listen"},
		{"custom TURN listener", ":3480", "127.0.0.1:3480", ":3479", 49152, 49252, "--turn-listen"},
		{"custom WebRTC listener", "0.0.0.0:9443", ":3478", ":9443", 49152, 49252, "--rtc-udp-listen"},
		{"first relay port", ":49152", ":3478", ":3479", 49152, 49252, "TURN relay range"},
		{"last relay port", ":49252", ":3478", ":3479", 49152, 49252, "TURN relay range"},
		{"default TURN range", ":49200", "", "", 0, 0, "TURN relay range"},
		{"overridden TURN range", ":3480", ":3478", ":3479", 3480, 3500, "TURN relay range"},
		{"invalid TURN range", ":3480", ":3478", ":3479", -1, 49252, "TURN relay ports"},
		{"implicit TURN range overflow", ":3480", ":3478", ":3479", 65500, 0, "TURN relay range"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			err := validatePeerQUICListen(tc.listen, tc.turn, tc.rtc, tc.minPort, tc.maxPort)
			if tc.wantErr == "" {
				if err != nil {
					t.Fatal(err)
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
				t.Fatalf("got %v, want error containing %q", err, tc.wantErr)
			}
		})
	}
}

func TestPeerQUICFlagOverridesEnvironmentBeforeBootstrap(t *testing.T) {
	t.Setenv("CELLBRIDGE_PEER_QUIC_LISTEN", ":3478")
	dir := filepath.Join(t.TempDir(), "data")
	// An invalid DB path also keeps this test from starting a server if the check regresses.
	args := []string{"--data-dir", dir, "--db", t.TempDir(), "--turn-listen", ":3478", "--rtc-udp-listen", ":3479"}
	if err := runServer(args); err == nil || !strings.Contains(err.Error(), "--turn-listen") {
		t.Fatalf("expected TURN conflict from environment, got %v", err)
	}
	if err := runServer(append(args, "--peer-quic-listen", ":3479")); err == nil || !strings.Contains(err.Error(), "--rtc-udp-listen") {
		t.Fatalf("expected WebRTC conflict from CLI override, got %v", err)
	}
	if _, err := os.Stat(dir); !os.IsNotExist(err) {
		t.Fatalf("invalid address must fail before creating %s", dir)
	}
}

func TestPeerQUICStartupWithExistingUDPPort(t *testing.T) {
	// Stop after preflight by using a directory as the SQLite file.
	args := []string{"--auto-init=false", "--db", t.TempDir(), "--turn-listen", ":3478", "--rtc-udp-listen", ":3480"}
	for _, tc := range []struct{ name, env, flag, want string }{
		{"legacy config", "", "", "open sqlite store"},
		{"environment off", "off", "", "open sqlite store"},
		{"flag off", ":3480", "off", "open sqlite store"},
		{"explicit default", "off", "0.0.0.0:3480", "--rtc-udp-listen"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("CELLBRIDGE_PEER_QUIC_LISTEN", tc.env)
			input := args
			if tc.flag != "" {
				input = append(input, "--peer-quic-listen", tc.flag)
			}
			if err := runServer(input); err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("got %v, expected %q", err, tc.want)
			}
		})
	}
}
