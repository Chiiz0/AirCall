package pb

import (
	"fmt"
	"time"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/google/uuid"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"
)

// WireFormat identifies whether a WebSocket peer speaks binary Protobuf or canonical JSON.
type WireFormat int

const (
	WireFormatProtobuf WireFormat = iota
	WireFormatJSON
)

var (
	jsonMarshaler = protojson.MarshalOptions{
		UseProtoNames:   true,
		EmitUnpopulated: false,
	}
	jsonUnmarshaler = protojson.UnmarshalOptions{
		DiscardUnknown: true,
	}
)

// EncodeEnvelope serializes an Envelope into either binary Protobuf or canonical snake_case JSON.
func EncodeEnvelope(env *bridgev1.Envelope, format WireFormat) ([]byte, error) {
	if env == nil {
		return nil, fmt.Errorf("nil envelope")
	}
	if env.MsgId == "" {
		env.MsgId = uuid.NewString()
	}
	if env.TimestampMs == 0 {
		env.TimestampMs = time.Now().UnixMilli()
	}
	switch format {
	case WireFormatJSON:
		return jsonMarshaler.Marshal(env)
	default:
		return proto.Marshal(env)
	}
}

// DecodeEnvelope parses either binary Protobuf or canonical JSON into an Envelope.
func DecodeEnvelope(raw []byte, format WireFormat) (*bridgev1.Envelope, error) {
	env := &bridgev1.Envelope{}
	var err error
	switch format {
	case WireFormatJSON:
		err = jsonUnmarshaler.Unmarshal(raw, env)
	default:
		err = proto.Unmarshal(raw, env)
	}
	if err != nil {
		return nil, err
	}
	return env, nil
}
