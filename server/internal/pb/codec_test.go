package pb

import (
	"testing"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
)

func TestDualProtobufAndJSONCodecRoundtrip(t *testing.T) {
	orig := &bridgev1.Envelope{
		Seq:        99,
		Ack:        14,
		Type:       "call.dtmf",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
		Payload: &bridgev1.Envelope_CallDtmf{
			CallDtmf: &bridgev1.CallDtmf{
				CallId:     "call-dtmf-1",
				Digit:      "#",
				DurationMs: 160,
			},
		},
	}

	for _, format := range []WireFormat{WireFormatProtobuf, WireFormatJSON} {
		raw, err := EncodeEnvelope(orig, format)
		if err != nil {
			t.Fatalf("EncodeEnvelope(%v): %v", format, err)
		}
		decoded, err := DecodeEnvelope(raw, format)
		if err != nil {
			t.Fatalf("DecodeEnvelope(%v): %v", format, err)
		}
		if decoded.Seq != 99 || decoded.GetCallDtmf().GetDigit() != "#" {
			t.Fatalf("roundtrip mismatch (%v): %+v", format, decoded)
		}
	}
}
