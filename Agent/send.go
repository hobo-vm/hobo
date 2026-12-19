package main

import (
	"errors"
	"fmt"
	"time"
)

// How long sendAll waits for the host to make room before it gives up, and between two tries at
// most. Generous, since a host can be slow for good reasons, as when `hobo exec`'s output goes to
// a pager nobody is scrolling; but bounded, so that one that never reads again ends in an error.
const (
	sendRoomLimit    = 5 * time.Minute
	sendRoomMaxPause = 50 * time.Millisecond
)

var errNoRoom = errors.New("the host made no room for more data")

// sendAll sends all of b through send, which sends some of what it is given and says how much. A
// socket that refuses a send while its peer has no room, rather than wait as a blocking one should,
// fails it with an error that isNoRoom knows: nothing was sent then, so it is sent again after a
// pause. So is a send that says it sent nothing, without an error. The limit is on the pauses since
// anything was last sent, added up rather than read off a clock, which can jump when the VM is
// paused for a snapshot.
func sendAll(b []byte, send func([]byte) (int, error), isNoRoom func(error) bool, pause func(time.Duration)) (int, error) {
	sent := 0
	next, waited := time.Millisecond, time.Duration(0)
	for sent < len(b) {
		n, err := send(b[sent:])
		if err != nil && !isNoRoom(err) {
			return sent, err
		}
		if err == nil && n > 0 {
			sent += n
			next, waited = time.Millisecond, 0
			continue
		}
		if waited >= sendRoomLimit {
			return sent, fmt.Errorf("%w within %v", errNoRoom, sendRoomLimit)
		}
		pause(next)
		waited += next
		next = min(2*next, sendRoomMaxPause)
	}
	return sent, nil
}
