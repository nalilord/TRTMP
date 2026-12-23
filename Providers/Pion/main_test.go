package main

import (
	"fmt"
	"sync"
	"testing"

	"github.com/pion/webrtc/v4"
)

func TestConfiguration(t *testing.T) {
	id := call(0, 1, 0, nil, nil, 0)
	defer call(id, 9, 0, nil, nil, 0)
	for _, uri := range []string{"http:example.test", "stun:user:password@example.test", "turn:user@example.test", "turn:user:%XY@example.test"} {
		if call(id, 14, 1, []byte(uri), nil, 0) >= 0 {
			t.Fatal("accepted invalid server")
		}
	}
	if call(id, 14, 1, []byte("turn:probe:test%40value@192.0.2.2:3478"), nil, 0) != 0 {
		t.Fatal("rejected TURN configuration")
	}
	cfg := peers[id].config
	if cfg.ICETransportPolicy != webrtc.ICETransportPolicyRelay || len(cfg.ICEServers) != 1 ||
		cfg.ICEServers[0].Username != "probe" || cfg.ICEServers[0].Credential != "test@value" ||
		cfg.ICEServers[0].URLs[0] != "turn:192.0.2.2:3478" {
		t.Fatal("incorrect TURN configuration")
	}
}

func TestIndependentPeerCleanup(t *testing.T) {
	const audio = "audio 9 UDP/TLS/RTP/SAVPF 111\r\na=mid:0\r\na=recvonly\r\n"
	var wg sync.WaitGroup
	for i := 0; i < 4; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for n := 0; n < 10; n++ {
				id := call(0, 1, 0, nil, nil, 0)
				if call(id, 8, 0, []byte(audio), nil, 0) != 0 || call(id, 8, 0, []byte(audio), nil, 0) != -1 {
					t.Error("unexpected track admission")
				}
				if call(id, 9, 0, nil, nil, 0) != 0 || call(id, 5, 0, nil, nil, 0) != -1 {
					t.Error("stale handle")
				}
			}
		}()
	}
	wg.Wait()
	if len(peers) != 0 {
		t.Fatal("peer registry retained closed peers")
	}
}

func TestTrackBindings(t *testing.T) {
	p := peer{}
	video := "video 9 UDP/TLS/RTP/SAVPF 102\r\na=mid:1\r\na=fmtp:102 packetization-mode=1;profile-level-id=42e01f\r\na=rtcp-fb:102 nack pli\r\na=ssrc:%d cname:probe\r\n"
	if p.add(1, fmt.Sprintf(video, 0)) == nil || p.add(1, fmt.Sprintf(video, 42)) != nil {
		t.Fatal("invalid binding decision")
	}
	b := p.bindings[1]
	if b.mid != "1" || b.ssrc != 42 || b.codec.PayloadType != 102 || b.codec.MimeType != webrtc.MimeTypeH264 || b.codec.ClockRate != 90000 ||
		len(b.codec.RTCPFeedback) != 1 || b.codec.RTCPFeedback[0].Parameter != "pli" || cap(b.queue) != 256 {
		t.Fatal("binding mismatch")
	}
}
