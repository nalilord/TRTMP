// Disposable test TURN server. Both listener and relay sockets are loopback only.
package main

import (
	"fmt"
	"net"
	"os"
	"time"

	"github.com/pion/turn/v5"
)

func main() {
	password := os.Getenv("TRTMP_TEST_TURN_PASSWORD")
	if len(password) < 24 {
		os.Exit(2)
	}
	const realm = "trtmp.test"
	const host = "127.0.0.1"
	conn, err := net.ListenPacket("udp4", host+":0")
	if err != nil {
		panic(err)
	}
	defer conn.Close()
	key := turn.GenerateAuthKey("probe", realm, password)
	srv, err := turn.NewServer(turn.ServerConfig{
		Realm: realm,
		AuthHandler: func(r *turn.RequestAttributes) (string, []byte, bool) {
			if r.Username != "probe" {
				return "", nil, false
			}
			return "probe", key, true
		},
		PacketConnConfigs: []turn.PacketConnConfig{{
			PacketConn: conn, RelayAddressGenerator: &turn.RelayAddressGeneratorStatic{RelayAddress: net.ParseIP(host), Address: host},
			PermissionHandler: func(_ net.Addr, ip net.IP) bool { return ip.Equal(net.ParseIP(host)) },
		}},
	})
	if err != nil {
		panic(err)
	}
	defer srv.Close()
	fmt.Println(conn.LocalAddr())
	time.Sleep(time.Minute)
}
