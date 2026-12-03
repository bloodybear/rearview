// Product bridge. RGBA is borrowed only for the duration of Read. JSON is owned
// by Go's C allocator until Free. The original embedded CJK model is unchanged.
package main

/*
#include <stdlib.h>
*/
import "C"
import (
	"context"
	"encoding/json"
	"github.com/y3owk1n/yomi"
	"github.com/y3owk1n/yomi/models/cjk"
	"image"
	"math"
	"sync"
	"time"
	"unsafe"
)

var requests = struct {
	sync.Mutex
	next     uint64
	values   map[uint64]context.CancelFunc
	contexts map[uint64]context.Context
}{values: make(map[uint64]context.CancelFunc), contexts: make(map[uint64]context.Context)}
var engineLock sync.Mutex
var engine *yomi.Engine

//export RearviewYomiNewRequest
func RearviewYomiNewRequest() C.ulonglong {
	requests.Lock()
	defer requests.Unlock()
	requests.next++
	id := requests.next
	ctx, cancel := context.WithCancel(context.Background())
	requests.values[id] = cancel
	requests.contexts[id] = ctx
	return C.ulonglong(id)
}

//export RearviewYomiCancel
func RearviewYomiCancel(id C.ulonglong) {
	requests.Lock()
	defer requests.Unlock()
	if cancel := requests.values[uint64(id)]; cancel != nil {
		cancel()
	}
}

//export RearviewYomiRelease
func RearviewYomiRelease(id C.ulonglong) {
	requests.Lock()
	defer requests.Unlock()
	if cancel := requests.values[uint64(id)]; cancel != nil {
		cancel()
	}
	delete(requests.values, uint64(id))
	delete(requests.contexts, uint64(id))
}

//export RearviewYomiReadRequest
func RearviewYomiReadRequest(id C.ulonglong, data unsafe.Pointer, width, height, stride C.int, scale C.double) *C.char {
	reply := struct {
		Lines   []yomi.Line `json:"lines"`
		Error   string      `json:"error,omitempty"`
		ModelMS float64     `json:"model_ms"`
		ReadMS  float64     `json:"read_ms"`
	}{}
	requests.Lock()
	ctx := requests.contexts[uint64(id)]
	requests.Unlock()
	if ctx == nil || data == nil || width <= 0 || height <= 0 || int64(stride) < int64(width)*4 || math.IsNaN(float64(scale)) || math.IsInf(float64(scale), 0) || scale < 1 {
		reply.Error = "invalid request or frame"
	} else {
		engineLock.Lock()
		defer engineLock.Unlock()
		if err := ctx.Err(); err != nil {
			reply.Error = err.Error()
		} else {
			started := time.Now()
			if engine == nil {
				model, err := cjk.Model()
				if err != nil {
					reply.Error = err.Error()
				} else {
					engine = yomi.New(model, yomi.WithWorkers(4))
				}
			}
			reply.ModelMS = float64(time.Since(started).Nanoseconds()) / 1e6
			if reply.Error == "" {
				frame := &image.RGBA{Pix: unsafe.Slice((*byte)(data), int(stride)*int(height)), Stride: int(stride), Rect: image.Rect(0, 0, int(width), int(height))}
				started = time.Now()
				lines, err := engine.Read(ctx, frame, float64(scale))
				reply.ReadMS = float64(time.Since(started).Nanoseconds()) / 1e6
				if err != nil {
					reply.Error = err.Error()
				} else {
					reply.Lines = lines
				}
			}
		}
	}
	value, _ := json.Marshal(reply)
	return C.CString(string(value))
}

//export RearviewYomiFree
func RearviewYomiFree(value unsafe.Pointer) { C.free(value) }
func main()                                 {}
