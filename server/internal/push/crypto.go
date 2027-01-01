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

// EncryptedAlertEnvelope is the plaintext JSON sealed inside AES-256-GCM for hardware/system alerts.
type EncryptedAlertEnvelope struct {
	AlertID     string `json:"alert_id"`
	Severity    string `json:"severity"`
	Title       string `json:"title"`
	Body        string `json:"body"`
	TimestampMs int64  `json:"timestamp_ms"`
}

func sealJSONAESGCM(key []byte, v any) (string, error) {
	if len(key) != 32 {
		return "", fmt.Errorf("aes-256-gcm key must be 32 bytes, got %d", len(key))
	}
	plaintext, err := json.Marshal(v)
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

func openJSONAESGCM(key []byte, combinedBase64 string, dst any) error {
	if len(key) != 32 {
		return fmt.Errorf("aes-256-gcm key must be 32 bytes, got %d", len(key))
	}
	combined, err := base64.StdEncoding.DecodeString(combinedBase64)
	if err != nil {
		return fmt.Errorf("base64 decode: %w", err)
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return err
	}
	nonceSize := gcm.NonceSize()
	if len(combined) < nonceSize+gcm.Overhead() {
		return errors.New("ciphertext shorter than nonce + tag")
	}
	nonce := combined[:nonceSize]
	ciphertextAndTag := combined[nonceSize:]
	plaintext, err := gcm.Open(nil, nonce, ciphertextAndTag, nil)
	if err != nil {
		return fmt.Errorf("aes-gcm open failed: %w", err)
	}
	if err := json.Unmarshal(plaintext, dst); err != nil {
		return fmt.Errorf("unmarshal decrypted payload: %w", err)
	}
	return nil
}

// EncryptSMSPayload seals an SmsInbound message using a 32-byte AES-256-GCM pre-shared key.
func EncryptSMSPayload(key []byte, msg *bridgev1.SmsInbound) (string, error) {
	return sealJSONAESGCM(key, EncryptedSMSEnvelope{
		MsgID:       msg.MsgId,
		SubID:       msg.SubId,
		SlotIndex:   msg.SlotIndex,
		SimLabel:    msg.SimLabel,
		Sender:      msg.Sender,
		Body:        msg.Body,
		TimestampMs: msg.TimestampMs,
		IsFlashSMS:  msg.IsFlashSms,
	})
}

// DecryptSMSPayload opens a base64 CryptoKit-compatible AES-256-GCM combined sealed box.
func DecryptSMSPayload(key []byte, combinedBase64 string) (*EncryptedSMSEnvelope, error) {
	var out EncryptedSMSEnvelope
	if err := openJSONAESGCM(key, combinedBase64, &out); err != nil {
		return nil, err
	}
	return &out, nil
}

// EncryptVoIPPayload seals a PushKit VoIPCallPayload using the user's 32-byte AES-256-GCM key so
// neither the Official App Store Push Relay nor Apple APNs sees caller numbers or SDP offers.
func EncryptVoIPPayload(key []byte, call VoIPCallPayload) (string, error) {
	return sealJSONAESGCM(key, call)
}

// DecryptVoIPPayload opens an AES-256-GCM encrypted VoIPCallPayload.
func DecryptVoIPPayload(key []byte, combinedBase64 string) (*VoIPCallPayload, error) {
	var out VoIPCallPayload
	if err := openJSONAESGCM(key, combinedBase64, &out); err != nil {
		return nil, err
	}
	return &out, nil
}

// EncryptAlertPayload seals a SystemAlert using the user's 32-byte AES-256-GCM key.
func EncryptAlertPayload(key []byte, alert *bridgev1.SystemAlert) (string, error) {
	return sealJSONAESGCM(key, EncryptedAlertEnvelope{
		AlertID:     alert.AlertId,
		Severity:    alert.Severity,
		Title:       alert.Title,
		Body:        alert.Body,
		TimestampMs: alert.TimestampMs,
	})
}

// DecryptAlertPayload opens an AES-256-GCM encrypted SystemAlert.
func DecryptAlertPayload(key []byte, combinedBase64 string) (*EncryptedAlertEnvelope, error) {
	var out EncryptedAlertEnvelope
	if err := openJSONAESGCM(key, combinedBase64, &out); err != nil {
		return nil, err
	}
	return &out, nil
}
