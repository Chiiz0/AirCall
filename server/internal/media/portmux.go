package media

import (
	"io"
	"net"
	"sync"
	"time"
)

const singlePortPeekTimeout = 5 * time.Second

// SplitSinglePortTCP demultiplexes a single TCP listener (e.g. `:8443` or `:9443`) into:
//  1. `httpOrTLS`: TLS 1.2/1.3 (HTTPS, WSS `/ws`, mTLS `/ws/peer`) or plain HTTP connections.
//  2. `iceTCP`: RFC 6544 / RFC 4571 WebRTC ICE-TCP passive host connections (`webrtc.NewICETCPMux`).
//
// Classification inspects the first 4 bytes without consuming them:
//   - RFC 4571 ICE-TCP initial packet starts with `[2-byte big-endian length (20..512)]` followed by
//     STUN Binding Request message type `0x00 0x01` (whereas TLS starts with `0x16 0x03` -> length 5635,
//     and plain HTTP starts with ASCII methods `'G'`, `'P'`, `'H'`, `'O'` -> length >= 16384).
func SplitSinglePortTCP(raw net.Listener) (httpOrTLS net.Listener, iceTCP net.Listener) {
	tlsLn := newChanListener(raw.Addr())
	iceLn := newChanListener(raw.Addr())

	var closeRawOnce sync.Once
	closeRaw := func() error {
		var err error
		closeRawOnce.Do(func() {
			err = raw.Close()
		})
		return err
	}
	tlsLn.onAllClosed = func() {
		if iceLn.isClosed() {
			_ = closeRaw()
		}
	}
	iceLn.onAllClosed = func() {
		if tlsLn.isClosed() {
			_ = closeRaw()
		}
	}

	go func() {
		defer tlsLn.shutdown()
		defer iceLn.shutdown()
		for {
			conn, err := raw.Accept()
			if err != nil {
				return
			}
			if tcp, ok := conn.(*net.TCPConn); ok {
				_ = tcp.SetNoDelay(true)
			}
			go classifyAndDispatch(conn, tlsLn, iceLn)
		}
	}()

	return tlsLn, iceLn
}

func classifyAndDispatch(conn net.Conn, tlsLn, iceLn *chanListener) {
	_ = conn.SetReadDeadline(time.Now().Add(singlePortPeekTimeout))
	var hdr [4]byte
	n, err := io.ReadFull(conn, hdr[:])
	_ = conn.SetReadDeadline(time.Time{})
	if err != nil && n == 0 {
		_ = conn.Close()
		return
	}

	rewound := &rewoundConn{
		Conn:   conn,
		prefix: hdr[:n],
	}

	if n == 4 && isRFC4571STUNBindingRequest(hdr) {
		if !iceLn.enqueue(rewound) {
			_ = rewound.Close()
		}
		return
	}
	if !tlsLn.enqueue(rewound) {
		_ = rewound.Close()
	}
}

func isRFC4571STUNBindingRequest(hdr [4]byte) bool {
	pktLen := int(hdr[0])<<8 | int(hdr[1])
	// RFC 5389 STUN header is 20 bytes (plus attributes <= 512 bytes in Pion TCPMuxDefault.handleConn);
	// STUN Binding Request message type is 0x0001.
	return pktLen >= 20 && pktLen <= 512 && hdr[2] == 0x00 && hdr[3] == 0x01
}

type rewoundConn struct {
	net.Conn
	mu     sync.Mutex
	prefix []byte
}

func (c *rewoundConn) Read(p []byte) (int, error) {
	c.mu.Lock()
	if len(c.prefix) > 0 {
		n := copy(p, c.prefix)
		c.prefix = c.prefix[n:]
		c.mu.Unlock()
		return n, nil
	}
	c.mu.Unlock()
	return c.Conn.Read(p)
}

type chanListener struct {
	addr        net.Addr
	ch          chan net.Conn
	closedCh    chan struct{}
	closeOnce   sync.Once
	onAllClosed func()
}

func newChanListener(addr net.Addr) *chanListener {
	return &chanListener{
		addr:     addr,
		ch:       make(chan net.Conn, 128),
		closedCh: make(chan struct{}),
	}
}

func (l *chanListener) Accept() (net.Conn, error) {
	select {
	case c, ok := <-l.ch:
		if !ok {
			return nil, net.ErrClosed
		}
		return c, nil
	case <-l.closedCh:
		return nil, net.ErrClosed
	}
}

func (l *chanListener) Close() error {
	l.shutdown()
	if l.onAllClosed != nil {
		l.onAllClosed()
	}
	return nil
}

func (l *chanListener) Addr() net.Addr {
	return l.addr
}

func (l *chanListener) isClosed() bool {
	select {
	case <-l.closedCh:
		return true
	default:
		return false
	}
}

func (l *chanListener) shutdown() {
	l.closeOnce.Do(func() {
		close(l.closedCh)
		for {
			select {
			case c := <-l.ch:
				if c != nil {
					_ = c.Close()
				}
			default:
				return
			}
		}
	})
}

func (l *chanListener) enqueue(c net.Conn) bool {
	select {
	case <-l.closedCh:
		return false
	default:
	}
	select {
	case l.ch <- c:
		return true
	case <-l.closedCh:
		return false
	}
}
