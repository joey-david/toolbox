package main

// Just enough of the Tuya LAN protocol (3.3) for one bulb: read status, set values.
// Frame: 55AA prefix, sequence, command, length | payload | CRC32, AA55 suffix. Payloads are
// AES-128-ECB JSON under the device's local key; control payloads carry a "3.3" header.

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"net"
	"strconv"
	"time"
)

const (
	tuyaPrefix  = 0x000055AA
	tuyaSuffix  = 0x0000AA55
	tuyaControl = 7
	tuyaQuery   = 10
)

var header33 = append([]byte("3.3"), make([]byte, 12)...)

// TuyaLink keeps one TCP connection open: the bulb accepts a single local client, and
// reconnecting costs a round trip.
type TuyaLink struct {
	id, ip string
	block  cipher.Block
	conn   net.Conn
	seq    uint32
}

func NewTuyaLink(id, ip, key string) (*TuyaLink, error) {
	block, err := aes.NewCipher([]byte(key))
	if err != nil {
		return nil, fmt.Errorf("bad TECKIN_LOCAL_KEY: %v", err)
	}
	return &TuyaLink{id: id, ip: ip, block: block}, nil
}

func (t *TuyaLink) encrypt(data []byte) []byte {
	pad := aes.BlockSize - len(data)%aes.BlockSize
	data = append(append([]byte{}, data...), bytes.Repeat([]byte{byte(pad)}, pad)...)
	for i := 0; i < len(data); i += aes.BlockSize {
		t.block.Encrypt(data[i:i+aes.BlockSize], data[i:i+aes.BlockSize])
	}
	return data
}

func (t *TuyaLink) decrypt(data []byte) ([]byte, error) {
	if len(data) == 0 || len(data)%aes.BlockSize != 0 {
		return nil, errors.New("reply is not whole AES blocks")
	}
	out := make([]byte, len(data))
	for i := 0; i < len(data); i += aes.BlockSize {
		t.block.Decrypt(out[i:i+aes.BlockSize], data[i:i+aes.BlockSize])
	}
	pad := int(out[len(out)-1])
	if pad == 0 || pad > aes.BlockSize || pad > len(out) {
		return nil, errors.New("bad padding")
	}
	return out[:len(out)-pad], nil
}

func (t *TuyaLink) frame(command uint32, payload []byte, seq uint32) []byte {
	var buf bytes.Buffer
	binary.Write(&buf, binary.BigEndian, [4]uint32{tuyaPrefix, seq, command, uint32(len(payload) + 8)})
	buf.Write(payload)
	binary.Write(&buf, binary.BigEndian, [2]uint32{crc32.ChecksumIEEE(buf.Bytes()), tuyaSuffix})
	return buf.Bytes()
}

// parse decodes one received frame into its command and JSON body (nil for an empty ack).
func (t *TuyaLink) parse(header, rest []byte) (uint32, map[string]any, error) {
	if binary.BigEndian.Uint32(header) != tuyaPrefix || len(rest) != int(binary.BigEndian.Uint32(header[12:])) || len(rest) < 8 {
		return 0, nil, errors.New("not a Tuya frame")
	}
	command := binary.BigEndian.Uint32(header[8:])
	payload, tail := rest[:len(rest)-8], rest[len(rest)-8:]
	whole := append(append([]byte{}, header...), payload...)
	if binary.BigEndian.Uint32(tail[4:]) != tuyaSuffix || binary.BigEndian.Uint32(tail) != crc32.ChecksumIEEE(whole) {
		return 0, nil, errors.New("corrupt Tuya frame")
	}
	if len(payload) >= 4 && binary.BigEndian.Uint32(payload)&0xFFFFFF00 == 0 {
		payload = payload[4:] // return code
	}
	if bytes.HasPrefix(payload, []byte("3.3")) {
		payload = payload[len(header33):]
	}
	if len(payload) == 0 {
		return command, nil, nil
	}
	plain, err := t.decrypt(payload)
	var message map[string]any
	if err == nil {
		err = json.Unmarshal(plain, &message)
	}
	if err != nil {
		return 0, nil, errors.New("couldn't decrypt the bulb's reply: check the local key")
	}
	return command, message, nil
}

func (t *TuyaLink) close() {
	if t.conn != nil {
		t.conn.Close()
	}
	t.conn = nil
}

// request sends one command and returns the reply to it, skipping status pushes the bulb sends on its own.
func (t *TuyaLink) request(command uint32, data map[string]any) (map[string]any, error) {
	body, _ := json.Marshal(data)
	payload := t.encrypt(body)
	if command == tuyaControl {
		payload = append(append([]byte{}, header33...), payload...)
	}
	var last error
	for attempt := 0; attempt < 2; attempt++ { // a kept-open socket may have gone stale: reconnect once
		message, err := t.exchange(command, payload)
		if err == nil {
			return message, nil
		}
		t.close()
		last = err
	}
	return nil, last
}

func (t *TuyaLink) exchange(command uint32, payload []byte) (map[string]any, error) {
	if t.conn == nil {
		conn, err := net.DialTimeout("tcp", net.JoinHostPort(t.ip, "6668"), 3*time.Second)
		if err != nil {
			return nil, err
		}
		t.conn = conn
	}
	t.seq++
	t.conn.SetDeadline(time.Now().Add(3 * time.Second))
	if _, err := t.conn.Write(t.frame(command, payload, t.seq)); err != nil {
		return nil, err
	}
	for {
		header := make([]byte, 16)
		if _, err := io.ReadFull(t.conn, header); err != nil {
			return nil, err
		}
		rest := make([]byte, binary.BigEndian.Uint32(header[12:]))
		if len(rest) > 4096 {
			return nil, errors.New("oversized Tuya frame")
		}
		if _, err := io.ReadFull(t.conn, rest); err != nil {
			return nil, err
		}
		got, message, err := t.parse(header, rest)
		if err != nil {
			return nil, err
		}
		if got == command {
			return message, nil
		}
	}
}

func (t *TuyaLink) stamp() string { return strconv.FormatInt(time.Now().Unix(), 10) }

func (t *TuyaLink) Status() (map[string]any, error) {
	return t.request(tuyaQuery, map[string]any{"gwId": t.id, "devId": t.id, "uid": t.id, "t": t.stamp()})
}

func (t *TuyaLink) Set(dps map[string]any) (map[string]any, error) {
	return t.request(tuyaControl, map[string]any{"devId": t.id, "uid": t.id, "t": t.stamp(), "dps": dps})
}
