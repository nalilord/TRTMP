// Optional x64 C ABI. Peer calls are serialized by the Pascal owner.
package main

import "C"
import (
	"errors"
	"io"
	"net/url"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"

	"github.com/pion/interceptor"
	"github.com/pion/rtcp"
	"github.com/pion/webrtc/v4"
)

type binding struct {
	mid   string
	kind  webrtc.RTPCodecType
	codec webrtc.RTPCodecParameters
	ssrc  webrtc.SSRC
	track *webrtc.TrackLocalStaticRTP
	queue chan []byte
}

type peer struct {
	config   webrtc.Configuration
	pc       *webrtc.PeerConnection
	bindings [2]*binding
}

var peers = map[int]*peer{}
var mu sync.Mutex
var next int
var invalid = errors.New("invalid peer operation")

func (b *binding) read(r io.Reader) {
	buf := make([]byte, 65535)
	for {
		n, err := r.Read(buf)
		if err != nil {
			return
		}
		if n < 4 || n > 4096 {
			continue
		}
		select {
		case b.queue <- append([]byte(nil), buf[:n]...):
		default:
		}
	}
}

func (p *peer) add(index int, media string) error {
	if p.pc != nil || p.bindings[index] != nil {
		return invalid
	}
	b := &binding{queue: make(chan []byte, 256)}
	fields := strings.Fields(media)
	if len(fields) < 4 {
		return invalid
	}
	pt, err := strconv.ParseUint(fields[3], 10, 7)
	if err != nil {
		return err
	}
	b.codec.PayloadType = webrtc.PayloadType(pt)
	if index == 0 {
		b.kind = webrtc.RTPCodecTypeAudio
		b.codec.MimeType = webrtc.MimeTypeOpus
		b.codec.ClockRate = 48000
		b.codec.Channels = 2
	} else {
		b.kind = webrtc.RTPCodecTypeVideo
		b.codec.MimeType = webrtc.MimeTypeH264
		b.codec.ClockRate = 90000
	}
	for _, line := range strings.Split(media, "\r\n") {
		switch {
		case strings.HasPrefix(line, "a=mid:"):
			b.mid = line[6:]
		case strings.HasPrefix(line, "a=ssrc:"):
			num, _, _ := strings.Cut(line[7:], " ")
			value, e := strconv.ParseUint(num, 10, 32)
			if e != nil || value == 0 {
				return invalid
			}
			b.ssrc = webrtc.SSRC(value)
		case strings.HasPrefix(line, "a=fmtp:"):
			_, b.codec.SDPFmtpLine, _ = strings.Cut(line, " ")
		case strings.HasPrefix(line, "a=rtcp-fb:"):
			_, text, _ := strings.Cut(line, " ")
			t, param, _ := strings.Cut(text, " ")
			b.codec.RTCPFeedback = append(b.codec.RTCPFeedback, webrtc.RTCPFeedback{Type: t, Parameter: param})
		}
	}
	if b.mid == "" {
		return invalid
	}
	p.bindings[index] = b
	return nil
}

type readRTCP func([]byte) (int, interceptor.Attributes, error)

func (fn readRTCP) Read(buf []byte) (int, error) { n, _, err := fn(buf); return n, err }

func (p *peer) open() error {
	if p.pc != nil {
		return nil
	}
	m := &webrtc.MediaEngine{}
	for _, b := range p.bindings {
		if b != nil {
			if err := m.RegisterCodec(b.codec, b.kind); err != nil {
				return err
			}
		}
	}
	// Pascal owns reports, packetization, NACK and feedback pacing.
	api := webrtc.NewAPI(webrtc.WithMediaEngine(m), webrtc.WithInterceptorRegistry(&interceptor.Registry{}))
	p.config.BundlePolicy = webrtc.BundlePolicyMaxBundle
	pc, err := api.NewPeerConnection(p.config)
	if err != nil {
		return err
	}
	p.pc = pc
	pc.OnTrack(func(t *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		for _, b := range p.bindings {
			if b != nil && b.kind == t.Kind() && b.ssrc == 0 && t.PayloadType() == b.codec.PayloadType {
				b.read(readRTCP(t.Read))
				return
			}
		}
	})
	for _, b := range p.bindings {
		if b == nil {
			continue
		}
		var tr *webrtc.RTPTransceiver
		if b.ssrc != 0 {
			b.track, err = webrtc.NewTrackLocalStaticRTP(b.codec.RTPCodecCapability, b.mid, "trtmp")
			if err != nil {
				return err
			}
			init := webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendonly,
				SendEncodings: []webrtc.RTPEncodingParameters{{RTPCodingParameters: webrtc.RTPCodingParameters{SSRC: b.ssrc}}}}
			tr, err = pc.AddTransceiverFromTrack(b.track, init)
		} else {
			tr, err = pc.AddTransceiverFromKind(b.kind, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionRecvonly})
		}
		if err != nil {
			return err
		}
		if err = tr.SetMid(b.mid); err != nil {
			return err
		}
		if b.ssrc != 0 {
			go b.read(readRTCP(tr.Sender().Read))
		} else {
			go b.read(readRTCP(tr.Receiver().Read))
		}
	}
	return nil
}

func (p *peer) local(op, ms int) (string, error) {
	if err := p.open(); err != nil {
		return "", err
	}
	pc := p.pc
	var d webrtc.SessionDescription
	var err error
	if op == 3 {
		d, err = pc.CreateAnswer(nil)
	} else {
		d, err = pc.CreateOffer(&webrtc.OfferOptions{ICERestart: op == 10})
	}
	if err != nil {
		return "", err
	}
	complete := webrtc.GatheringCompletePromise(pc)
	if err = pc.SetLocalDescription(d); err != nil {
		return "", err
	}
	if op == 11 {
		return d.SDP, nil
	}
	select {
	case <-complete:
		return pc.LocalDescription().SDP, nil
	case <-time.After(time.Duration(ms) * time.Millisecond):
		return "", invalid
	}
}

func put(out unsafe.Pointer, cap int, data []byte) int {
	if len(data) > cap || out == nil {
		return -1
	}
	copy(unsafe.Slice((*byte)(out), cap), data)
	return len(data)
}

func call(id, op, arg int, data []byte, out unsafe.Pointer, cap int) int {
	if op == 0 {
		return 1
	}
	if op == 15 {
		return runtime.NumGoroutine()
	}
	if op == 16 {
		n, _ := runtime.ThreadCreateProfile(nil)
		return n
	}
	mu.Lock()
	p := peers[id]
	if op == 1 {
		next++
		peers[next] = &peer{}
		id = next
	}
	if op == 9 {
		delete(peers, id)
	}
	mu.Unlock()
	if op == 1 {
		return id
	}
	if p == nil {
		return -1
	}
	var err error
	switch op {
	case 2, 3, 10, 11, 12:
		var s string
		if op == 12 {
			if p.pc == nil {
				return -1
			}
			select {
			case <-webrtc.GatheringCompletePromise(p.pc):
				s = p.pc.LocalDescription().SDP
			case <-time.After(time.Duration(arg) * time.Millisecond):
				return -1
			}
		} else {
			s, err = p.local(op, arg)
		}
		if err != nil {
			return -1
		}
		if op != 3 {
			s = strings.ReplaceAll(s, "a=rtcp-mux\r\n", "a=rtcp-mux\r\na=rtcp-mux-only\r\n")
		}
		return put(out, cap, []byte(s))
	case 4:
		if err = p.open(); err != nil {
			return -1
		}
		kind := webrtc.SDPTypeAnswer
		if arg != 0 {
			kind = webrtc.SDPTypeOffer
		}
		err = p.pc.SetRemoteDescription(webrtc.SessionDescription{Type: kind, SDP: string(data)})
	case 5:
		if p.pc == nil {
			return 0
		}
		switch p.pc.ConnectionState() {
		case webrtc.PeerConnectionStateNew:
			return 0
		case webrtc.PeerConnectionStateConnecting:
			return 1
		case webrtc.PeerConnectionStateConnected:
			return 2
		case webrtc.PeerConnectionStateDisconnected:
			return 3
		case webrtc.PeerConnectionStateFailed:
			return 4
		default:
			return 5
		}
	case 6, 7:
		if arg < 0 || arg > 1 || p.bindings[arg] == nil || p.pc == nil {
			return -1
		}
		b := p.bindings[arg]
		if op == 6 {
			select {
			case packet := <-b.queue:
				return put(out, cap, packet)
			default:
				return 0
			}
		}
		if len(data) < 4 {
			return -1
		}
		if data[1] >= 192 && data[1] <= 223 {
			packets, e := rtcp.Unmarshal(data)
			if e != nil {
				return -1
			}
			err = p.pc.WriteRTCP(packets)
		} else if b.track != nil {
			_, err = b.track.Write(data)
		} else {
			return -1
		}
	case 8:
		if arg < 0 || arg > 1 {
			return -1
		}
		err = p.add(arg, string(data))
	case 9:
		if p.pc != nil {
			err = p.pc.Close()
		}
	case 14:
		if p.pc != nil || len(p.config.ICEServers) >= 16 {
			return -1
		}
		scheme, host, ok := strings.Cut(string(data), ":")
		if !ok || (scheme != "turn" && scheme != "stun" && scheme != "turns") {
			return -1
		}
		server := webrtc.ICEServer{}
		if userinfo, addr, found := strings.Cut(host, "@"); found {
			if scheme == "stun" {
				return -1
			}
			u, pass, found := strings.Cut(userinfo, ":")
			if !found {
				return -1
			}
			server.Username, err = url.PathUnescape(u)
			if err != nil {
				return -1
			}
			server.Credential, err = url.PathUnescape(pass)
			if err != nil {
				return -1
			}
			host = addr
		}
		server.URLs = []string{scheme + ":" + host}
		p.config.ICEServers = append(p.config.ICEServers, server)
		if arg == 1 {
			p.config.ICETransportPolicy = webrtc.ICETransportPolicyRelay
		}
	case 13:
		if p.pc == nil {
			return -1
		}
		mid, candidate, ok := strings.Cut(string(data), "\n")
		if !ok {
			return -1
		}
		err = p.pc.AddICECandidate(webrtc.ICECandidateInit{SDPMid: &mid, Candidate: candidate})
	default:
		return -1
	}
	if err != nil {
		return -1
	}
	return 0
}

//export trtmp_pion_v1
func trtmp_pion_v1(id, op, arg C.int, input unsafe.Pointer, n C.int, out unsafe.Pointer, size C.int) (result C.int) {
	defer func() {
		if recover() != nil {
			result = -1
		}
	}()
	if n < 0 || n > 65535 || size < 0 || size > 65535 || (n > 0 && input == nil) {
		return -1
	}
	return C.int(call(int(id), int(op), int(arg), C.GoBytes(input, n), out, int(size)))
}
func main() {}
