package main

import "testing"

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
