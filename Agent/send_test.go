package main

import (
	"bytes"
	"errors"
	"io"
	"testing"
	"time"
)

var errRefused = errors.New("refused")

func isRefused(err error) bool { return errors.Is(err, errRefused) }

// smallHost takes what fits in its room, and refuses a send when it has none, as viosock does. Each
// pause makes room again.
type smallHost struct {
	size, room int
	refusals   int
	got        bytes.Buffer
}

func (h *smallHost) send(b []byte) (int, error) {
	if h.room == 0 {
		h.refusals++
		return 0, errRefused
	}
	n := min(len(b), h.room)
	h.room -= n
	h.got.Write(b[:n])
	return n, nil
}

func (h *smallHost) Write(b []byte) (int, error) {
	return sendAll(b, h.send, isRefused, func(time.Duration) { h.room = h.size })
}

func TestFramesArriveWholeThroughAHostThatRefusesSendsWhileItIsFull(t *testing.T) {
	// Sizes that run out in a header, between a header and its payload, and within a payload.
	for _, size := range []int{1, 3, 5, 4096, 65536} {
		host := &smallHost{size: size, room: size}
		frames := &frameWriter{w: host}
		want := make([]byte, 200_000)
		for i := range want {
			want[i] = byte(i * 7 / 3)
		}
		for start := 0; start < len(want); start += 32 * 1024 {
			if err := frames.write(frameData, want[start:min(start+32*1024, len(want))]); err != nil {
				t.Fatal(err)
			}
		}
		if err := frames.write(frameData, nil); err != nil {
			t.Fatal(err)
		}
		if host.refusals == 0 {
			t.Fatalf("room for %d bytes: nothing was refused, so this tested nothing", size)
		}
		got, err := io.ReadAll(&dataReader{r: &host.got})
		if err != nil || !bytes.Equal(got, want) {
			t.Fatalf("room for %d bytes: %d of %d bytes arrived, or not the same ones: %v", size, len(got), len(want), err)
		}
	}
}

func TestSendGivesUpOnAHostThatNeverMakesRoom(t *testing.T) {
	var waited time.Duration
	first := true
	sent, err := sendAll([]byte("abc"), func([]byte) (int, error) {
		if first {
			first = false
			return 1, nil
		}
		return 0, errRefused
	}, isRefused, func(d time.Duration) {
		if d > sendRoomMaxPause {
			t.Fatalf("a pause of %v", d)
		}
		waited += d
	})
	if sent != 1 || !errors.Is(err, errNoRoom) {
		t.Fatalf("sent %d, %v", sent, err)
	}
	if waited < sendRoomLimit || waited > sendRoomLimit+sendRoomMaxPause {
		t.Fatalf("gave up after %v", waited)
	}
}

// A send that takes nothing without an error must not be tried again at once, forever.
func TestSendGivesUpOnSendsThatTakeNothing(t *testing.T) {
	var waited time.Duration
	sends := 0
	sent, err := sendAll([]byte("abc"), func([]byte) (int, error) {
		sends++
		if sends > 1 && waited == 0 {
			t.Fatal("sent again without a pause")
		}
		return 0, nil
	}, isRefused, func(d time.Duration) { waited += d })
	if sent != 0 || !errors.Is(err, errNoRoom) {
		t.Fatalf("sent %d, %v", sent, err)
	}
}

// The limit is on a host that takes nothing, not on how long a slow one takes altogether.
func TestSendKeepsGoingWhileAHostTakesSomething(t *testing.T) {
	var waited, sinceSent time.Duration
	b := make([]byte, 5)
	sent, err := sendAll(b, func([]byte) (int, error) {
		if sinceSent < sendRoomLimit/2 {
			return 0, errRefused
		}
		sinceSent = 0
		return 1, nil
	}, isRefused, func(d time.Duration) {
		waited += d
		sinceSent += d
	})
	if sent != len(b) || err != nil {
		t.Fatalf("sent %d, %v", sent, err)
	}
	if waited <= sendRoomLimit {
		t.Fatalf("waited only %v, so this tested nothing", waited)
	}
}

func TestSendStopsAtAnyOtherError(t *testing.T) {
	gone := errors.New("gone")
	sent, err := sendAll([]byte("abc"), func([]byte) (int, error) { return 0, gone }, isRefused, func(time.Duration) {
		t.Fatal("paused")
	})
	if sent != 0 || err != gone {
		t.Fatalf("sent %d, %v", sent, err)
	}
}

// failingOnce fails one write, having written part of it, and takes every other.
type failingOnce struct {
	bytes.Buffer
	writes, failAt, partial int
}

func (f *failingOnce) Write(b []byte) (int, error) {
	f.writes++
	if f.writes == f.failAt {
		n, _ := f.Buffer.Write(b[:min(f.partial, len(b))])
		return n, errRefused
	}
	return f.Buffer.Write(b)
}

// Whatever write fails, the host must never be told that the request succeeded, nor read a header
// out of the middle of the data: it gets whole frames, then the end of the connection.
func TestNothingIsSentAfterAFailedWrite(t *testing.T) {
	// Each frame is two writes, its header and its payload: these are "one"'s, "two"'s and the exit's.
	for failAt := 1; failAt <= 6; failAt++ {
		for _, partial := range []int{0, 2} {
			w := &failingOnce{failAt: failAt, partial: partial}
			frames := &frameWriter{w: w}
			stdout := streamWriter{frames, frameStdout}
			_, _ = stdout.Write([]byte("one"))
			_, _ = stdout.Write([]byte("two"))
			_ = frames.exit(0)
			if w.writes != failAt {
				t.Fatalf("write %d failed, and %d more followed", failAt, w.writes-failAt)
			}
			if err := frames.fail("no"); !errors.Is(err, errRefused) {
				t.Fatalf("write %d failed, and a later frame gave %v", failAt, err)
			}
			for {
				kind, payload, err := readFrame(&w.Buffer)
				if err != nil {
					break
				}
				if kind != frameStdout || (string(payload) != "one" && string(payload) != "two") {
					t.Fatalf("write %d failed after %d bytes, and the host read a %q frame: %q", failAt, partial, kind, payload)
				}
			}
		}
	}
}
