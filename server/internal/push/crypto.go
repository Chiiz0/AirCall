package push

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
)

// EncryptedSMSEnvelope is the plaintext JSON sealed inside AES-256-GCM for iOS NotificationServiceExt.
// Wire layout of the base64 output matches Apple CryptoKit AES.GCM.SealedBox.combined:
//
//	nonce (12 bytes) || ciphertext (N bytes) || gcm_tag (16 bytes)
type EncryptedSMSEnvelope struct {
	MsgID       string `json:"msg_id"`
	SubID       int32  `json:"sub_id"`
	SlotIndex   int32  `json:"slot_index"`
	SimLabel    string `json:"sim_label"`
	Sender      string `json:"sender"`
	Body        string `json:"body"`
	TimestampMs int64  `json:"timestamp_ms"`
	IsFlashSMS  bool   `json:"is_flash_sms"`
}

// EncryptSMSPayload seals an SmsInbound message using a 32-byte AES-256-GCM pre-shared key.
func EncryptSMSPayload(key []byte, msg *bridgev1.SmsInbound) (string, error) {
	if len(key) != 32 {
		return "", fmt.Errorf("aes-256-gcm key must be 32 bytes, got %d", len(key))
	}
	plainStruct := EncryptedSMSEnvelope{
		MsgID:       msg.MsgId,
		SubID:       msg.SubId,
		SlotIndex:   msg.SlotIndex,
		SimLabel:    msg.SimLabel,
		Sender:      msg.Sender,
		Body:        msg.Body,
		TimestampMs: msg.TimestampMs,
		IsFlashSMS:  msg.IsFlashSms,
	}
	plaintext, err := json.Marshal(plainStruct)
	if err != nil {
		return "", err
	}

	block, err := aes.NewCipher(key)
	if err != nil {
		return "", err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", err
	}

	nonce := make([]byte, gcm.NonceSize()) // 12 bytes
	if _, err := io.ReadFull(rand.Reader, nonce); err != nil {
		return "", err
	}

	combined := gcm.Seal(nonce, nonce, plaintext, nil)
	return base64.StdEncoding.EncodeToString(combined), nil
}

// DecryptSMSPayload opens a base64 CryptoKit-compatible AES-256-GCM combined sealed box.
func DecryptSMSPayload(key []byte, combinedBase64 string) (*EncryptedSMSEnvelope, error) {
	if len(key) != 32 {
		return nil, fmt.Errorf("aes-256-gcm key must be 32 bytes, got %d", len(key))
	}
	combined, err := base64.StdEncoding.DecodeString(combinedBase64)
	if err != nil {
		return nil, fmt.Errorf("base64 decode: %w", err)
	}

	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}

	nonceSize := gcm.NonceSize()
	if len(combined) < nonceSize+gcm.Overhead() {
		return nil, errors.New("ciphertext shorter than nonce + tag")
	}
	nonce := combined[:nonceSize]
	ciphertextAndTag := combined[nonceSize:]

	plaintext, err := gcm.Open(nil, nonce, ciphertextAndTag, nil)
	if err != nil {
		return nil, fmt.Errorf("aes-gcm open failed: %w", err)
	}

	var out EncryptedSMSEnvelope
	if err := json.Unmarshal(plaintext, &out); err != nil {
		return nil, fmt.Errorf("unmarshal decrypted sms: %w", err)
	}
	return &out, nil
}
