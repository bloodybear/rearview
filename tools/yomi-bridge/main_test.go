package main

import (
	"testing"
	"unsafe"
)

func TestRequestLifecycle(t *testing.T) {
	id := RearviewYomiNewRequest()
	requests.Lock()
	ctx := requests.contexts[uint64(id)]
	requests.Unlock()
	if ctx == nil || ctx.Err() != nil {
		t.Fatal("new context is missing or canceled")
	}
	RearviewYomiCancel(id)
	if ctx.Err() == nil {
		t.Fatal("cancellation was not propagated")
	}
	RearviewYomiRelease(id)
	requests.Lock()
	_, exists := requests.contexts[uint64(id)]
	requests.Unlock()
	if exists {
		t.Fatal("released context leaked")
	}
	RearviewYomiCancel(id)  // Late cancellation is safe.
	RearviewYomiRelease(id) // Release is idempotent.
	next := RearviewYomiNewRequest()
	defer RearviewYomiRelease(next)
	if next == id {
		t.Fatal("token reused")
	}
}

func TestInvalidRequestReturnsOwnedError(t *testing.T) {
	result := RearviewYomiReadRequest(0, nil, 0, 0, 0, 0)
	if result == nil {
		t.Fatal("invalid request must return an error object")
	}
	RearviewYomiFree(unsafe.Pointer(result))
}
