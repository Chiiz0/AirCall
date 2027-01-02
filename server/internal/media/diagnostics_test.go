package media

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/pion/rtp"
	"github.com/pion/webrtc/v4"
)

func TestMediaDiagnosticsRedactionAndPlaceholder(t *testing.T) {
	const callID = "sensitive-user-input"
	var pairs []icePairEvent
	var summaries []mediaSummary
	mgr, err := NewBridgeManager(BridgeManagerConfig{
		Diagnostics: func(id, event string, data any) {
			if id != callID {
				t.Fatalf("incorrect correlation key")
			}
			b, err := json.Marshal(data)
			if err != nil || len(b) > 4096 || strings.Contains(string(b), callID) ||
				strings.Contains(string(b), "192.0.2.") || strings.Contains(string(b), "62123") {
				t.Fatalf("invalid or sensitive diagnostics: %s (%v)", b, err)
			}
			switch event {
			case "ice_pair":
				pairs = append(pairs, data.(icePairEvent))
			case "media_summary":
				summaries = append(summaries, data.(mediaSummary))
			default:
				t.Fatalf("unexpected event %q", event)
			}
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer mgr.CloseAll()
	s, err := mgr.GetOrCreateSession(callID)
	if err != nil {
		t.Fatal(err)
	}

	pair := &webrtc.ICECandidatePair{
		Local: &webrtc.ICECandidate{
			Typ: webrtc.ICECandidateTypeHost, Protocol: webrtc.ICEProtocolUDP,
			Foundation: callID, Address: "192.0.2.3", Port: 62123,
		},
		Remote: &webrtc.ICECandidate{
			Typ: webrtc.ICECandidateTypeRelay, Protocol: webrtc.ICEProtocolUDP,
			RelatedAddress: "192.0.2.4", SDPMid: callID,
		},
	}
	s.recordPair(LegIOS, nil)
	s.recordPair(LegIOS, &webrtc.ICECandidatePair{})
	s.recordPair(LegIOS, pair)
	pair.Local.Typ, pair.Remote.Typ = webrtc.ICECandidateTypeHost, webrtc.ICECandidateTypePrflx
	pair.Local.Protocol, pair.Remote.Protocol = webrtc.ICEProtocolTCP, webrtc.ICEProtocolTCP
	s.recordPair(LegIOS, pair)

	pkt := &rtp.Packet{Header: rtp.Header{Version: 2, PayloadType: 111}, Payload: []byte(callID)}
	raw, err := pkt.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	if err := s.InjectRemotePeerRTP(LegIOS, raw); err != nil {
		t.Fatal(err)
	}
	if err := s.writeRTP(LegAndroid, s.iosToAndroid, pkt); err != nil {
		t.Fatal(err)
	}
	s.Close()
	s.Close()
	s.recordPair(LegAndroid, pair)
	if len(pairs) != 2 || pairs[0].RemoteType != "relay" || pairs[0].RemoteProtocol != "udp" ||
		pairs[1].RemoteType != "prflx" || pairs[1].RemoteProtocol != "tcp" {
		t.Fatalf("unexpected ICE observations: %+v", pairs)
	}
	if len(summaries) != 1 {
		t.Fatalf("got %d summaries", len(summaries))
	}
	ios, android := summaries[0].IOS, summaries[0].Android
	if !ios.ClientRelaySeen || ios.PairSelections != 2 || ios.LastPair != pairs[1] ||
		ios.WriteAttempts != 1 || ios.RTPReceived != 0 || ios.FirstRTPMs != -1 || ios.LastRTPMs != -1 {
		t.Fatalf("bad iOS summary: %+v", ios)
	}
	if android.PairSelections != 0 || android.ClientRelaySeen || android.WriteAttempts != 0 ||
		android.WritesBeforePair != 1 || android.WriteErrors != 0 {
		t.Fatalf("unpaired write marked as a client delivery: %+v", android)
	}
}

func TestMediaDiagnosticsSelectedTURN(t *testing.T) {
	turn, err := StartEmbeddedTURN(TURNConfig{
		ListenAddr: "127.0.0.1:0", PublicIP: "127.0.0.1", HMACSecret: "test-only",
	})
	if err != nil {
		t.Fatal(err)
	}
	defer turn.Close()
	selected := make(chan icePairEvent, 1)
	mgr, err := NewBridgeManager(BridgeManagerConfig{
		UDPListenAddr: "127.0.0.1:0",
		Diagnostics: func(_ string, event string, data any) {
			if event == "ice_pair" {
				select {
				case selected <- data.(icePairEvent):
				default:
				}
			}
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer mgr.CloseAll()
	session, err := mgr.GetOrCreateSession("turn-only")
	if err != nil {
		t.Fatal(err)
	}
	credentials := turn.IssueCredentials("private-device")
	client, err := webrtc.NewPeerConnection(webrtc.Configuration{
		ICETransportPolicy: webrtc.ICETransportPolicyRelay,
		ICEServers: []webrtc.ICEServer{{
			URLs: credentials.Urls[1:], Username: credentials.Username, Credential: credentials.Credential,
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	if _, err = client.AddTransceiverFromKind(webrtc.RTPCodecTypeAudio); err != nil {
		t.Fatal(err)
	}
	offer, err := client.CreateOffer(nil)
	if err != nil {
		t.Fatal(err)
	}
	gathered := webrtc.GatheringCompletePromise(client)
	if err = client.SetLocalDescription(offer); err != nil {
		t.Fatal(err)
	}
	select {
	case <-gathered:
	case <-time.After(5 * time.Second):
		t.Fatal("local TURN candidate gathering timed out")
	}
	answer, err := session.AcceptRemoteOffer(LegAndroid, client.LocalDescription().SDP)
	if err != nil {
		t.Fatal(err)
	}
	if err = client.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: answer}); err != nil {
		t.Fatal(err)
	}
	select {
	case event := <-selected:
		if event.Leg != "android" || event.RemoteType != "relay" || event.RemoteProtocol != "udp" {
			t.Fatalf("expected selected TURN path, got %+v", event)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("no selected client TURN pair")
	}
}
