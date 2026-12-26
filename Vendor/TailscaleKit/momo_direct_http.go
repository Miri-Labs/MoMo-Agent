// Copyright (c) MoMo Agent contributors. SPDX-License-Identifier: BSD-3-Clause
package main

/*
#include <errno.h>
#include <stddef.h>
#include <stdlib.h>

typedef void (*momo_stream_open_cb)(void *ctx, int result, char *meta_json);
typedef void (*momo_stream_read_cb)(void *ctx, int result, unsigned char *data);

static inline void momo_invoke_stream_open_cb(void *cb, void *ctx, int result, char *meta_json) {
	if (cb != NULL) {
		((momo_stream_open_cb)cb)(ctx, result, meta_json);
	}
}

static inline void momo_invoke_stream_read_cb(void *cb, void *ctx, int result, unsigned char *data) {
	if (cb != NULL) {
		((momo_stream_read_cb)cb)(ctx, result, data);
	}
}
*/
import "C"
import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"io"
	"math"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"
)

const (
	momoDirectErrGeneric   C.int = -1
	momoDirectErrTimeout   C.int = -2
	momoDirectErrCanceled  C.int = -3
	momoDirectErrLink      C.int = -4
	momoDirectErrInvalid   C.int = -5
	momoDirectErrBadHandle C.int = -6

	momoMaxAsyncReadBytes   = 256 * 1024
	momoAsyncCallbackWorker = 2
)

type momoDirectReq struct {
	Peer              string            `json:"peer"`
	Method            string            `json:"method"`
	Path              string            `json:"path"`
	Headers           map[string]string `json:"headers,omitempty"`
	Lane              string            `json:"lane,omitempty"`
	ResetLane         bool              `json:"reset_lane,omitempty"`
	TimeoutMs         int               `json:"timeout_ms,omitempty"`
	BodyIdleTimeoutMs int               `json:"body_idle_timeout_ms,omitempty"`
}

type momoDirectMeta struct {
	Status      int    `json:"status"`
	ContentType string `json:"content_type,omitempty"`
	RetryAfter  string `json:"retry_after,omitempty"`
	Proto       string `json:"proto,omitempty"`
}

type momoGzipReadCloser struct {
	base io.ReadCloser
	gz   *gzip.Reader
	eof  bool
}

func (g *momoGzipReadCloser) Read(p []byte) (int, error) {
	if g.eof {
		return 0, io.EOF
	}
	if g.gz == nil {
		gz, err := gzip.NewReader(g.base)
		if err != nil {
			if errors.Is(err, io.EOF) {
				g.eof = true
				return 0, io.EOF
			}
			return 0, err
		}
		g.gz = gz
	}
	return g.gz.Read(p)
}

func (g *momoGzipReadCloser) Close() error { return g.base.Close() }

type momoDirectStream struct {
	sd                C.int
	mu                sync.Mutex
	canceled          bool
	idleTimedOut      atomic.Bool
	body              io.ReadCloser
	cancel            context.CancelFunc
	bodyIdleTimeoutMs int
}

func (st *momoDirectStream) isCanceled() bool {
	st.mu.Lock()
	c := st.canceled
	st.mu.Unlock()
	return c
}

func (st *momoDirectStream) attachCancel(cancel context.CancelFunc, bodyIdleTimeoutMs int) bool {
	st.mu.Lock()
	defer st.mu.Unlock()
	if st.canceled {
		return false
	}
	st.cancel = cancel
	st.bodyIdleTimeoutMs = bodyIdleTimeoutMs
	return true
}

func (st *momoDirectStream) attachBody(body io.ReadCloser) bool {
	st.mu.Lock()
	defer st.mu.Unlock()
	if st.canceled {
		return false
	}
	st.body = body
	return true
}

func (st *momoDirectStream) currentBody() (io.ReadCloser, context.CancelFunc, int) {
	st.mu.Lock()
	defer st.mu.Unlock()
	return st.body, st.cancel, st.bodyIdleTimeoutMs
}

func (st *momoDirectStream) close() {
	st.mu.Lock()
	if st.canceled {
		st.mu.Unlock()
		return
	}
	st.canceled = true
	cancel, body := st.cancel, st.body
	st.cancel, st.body = nil, nil
	st.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if body != nil {
		go func() { _ = body.Close() }()
	}
}

var momoDirectStreams = struct {
	mu   sync.Mutex
	next C.int
	m    map[C.int]*momoDirectStream
}{next: 1, m: make(map[C.int]*momoDirectStream)}

func allocDirectHTTPStream(sd C.int) C.int {
	st := &momoDirectStream{sd: sd}
	momoDirectStreams.mu.Lock()
	defer momoDirectStreams.mu.Unlock()
	id := momoDirectStreams.next
	for {
		if id <= 0 {
			id = 1
		}
		if momoDirectStreams.m[id] == nil {
			break
		}
		id++
	}
	momoDirectStreams.next = id + 1
	momoDirectStreams.m[id] = st
	return id
}

func classifyDirectError(err error, timedOut bool) C.int {
	if timedOut || errors.Is(err, context.DeadlineExceeded) {
		return momoDirectErrTimeout
	}
	var netErr net.Error
	if errors.As(err, &netErr) && netErr.Timeout() {
		return momoDirectErrTimeout
	}
	if errors.Is(err, context.Canceled) {
		return momoDirectErrCanceled
	}
	if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) ||
		errors.Is(err, net.ErrClosed) || errors.Is(err, syscall.ECONNRESET) ||
		errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, syscall.EPIPE) ||
		errors.Is(err, syscall.EHOSTUNREACH) || errors.Is(err, syscall.ENETUNREACH) {
		return momoDirectErrLink
	}
	msg := strings.ToLower(err.Error())
	if strings.Contains(msg, "timeout") || strings.Contains(msg, "deadline") {
		return momoDirectErrTimeout
	}
	for _, needle := range []string{"reset", "refused", "closed", "broken pipe", "eof", "could not be established", "connection lost", "goaway", "stream error"} {
		if strings.Contains(msg, needle) {
			return momoDirectErrLink
		}
	}
	return momoDirectErrGeneric
}

func closeMoMoDirectStreams(sd C.int) {
	momoDirectStreams.mu.Lock()
	var victims []*momoDirectStream
	for id, st := range momoDirectStreams.m {
		if st.sd == sd {
			delete(momoDirectStreams.m, id)
			victims = append(victims, st)
		}
	}
	momoDirectStreams.mu.Unlock()
	for _, st := range victims {
		st.close()
	}
}

func openDirectHTTPStream(sd C.int, bridge *momoClientBridge, spec momoDirectReq, bodyBytes []byte) (C.int, momoDirectMeta, C.int, error) {
	return openDirectHTTPStreamWithID(sd, 0, bridge, spec, bodyBytes)
}

func openDirectHTTPStreamWithID(sd C.int, preallocID C.int, bridge *momoClientBridge, spec momoDirectReq, bodyBytes []byte) (C.int, momoDirectMeta, C.int, error) {
	id := preallocID
	if id <= 0 {
		id = allocDirectHTTPStream(sd)
	}
	momoDirectStreams.mu.Lock()
	st := momoDirectStreams.m[id]
	momoDirectStreams.mu.Unlock()
	if st == nil {
		return 0, momoDirectMeta{}, momoDirectErrCanceled, context.Canceled
	}
	fail := func(code C.int, err error) (C.int, momoDirectMeta, C.int, error) {
		closeDirectHTTPStream(id)
		return 0, momoDirectMeta{}, code, err
	}

	peer, err := bridge.validatePeer(spec.Peer)
	if err != nil {
		return fail(momoDirectErrInvalid, err)
	}
	method := strings.ToUpper(strings.TrimSpace(spec.Method))
	if method == "" {
		method = http.MethodGet
	}
	if !strings.HasPrefix(spec.Path, "/") || strings.HasPrefix(spec.Path, "//") || strings.ContainsAny(spec.Path, "#\r\n") {
		return fail(momoDirectErrInvalid, errors.New("invalid request path"))
	}

	laneName := strings.ToLower(strings.TrimSpace(spec.Lane))
	lane := bridge.lanes[laneName]
	if lane == nil {
		lane = bridge.lanes["bulk"]
	}
	if spec.ResetLane {
		lane.reset()
	}

	ctx, cancel := context.WithCancel(bridge.baseCtx)
	if !st.attachCancel(cancel, spec.BodyIdleTimeoutMs) {
		cancel()
		return fail(momoDirectErrCanceled, context.Canceled)
	}

	var bodyReader io.Reader
	if len(bodyBytes) > 0 {
		bodyReader = bytes.NewReader(bodyBytes)
	}
	req, err := http.NewRequestWithContext(ctx, method, "http://"+peer+spec.Path, bodyReader)
	if err != nil {
		return fail(momoDirectErrInvalid, err)
	}
	req.Host = peer
	if len(bodyBytes) > 0 {
		req.ContentLength = int64(len(bodyBytes))
	}
	hasAcceptEncoding, hasRange := false, false
	for k, v := range spec.Headers {
		lower := strings.ToLower(strings.TrimSpace(k))
		if lower == "" || lower == "host" || lower == "content-length" {
			continue
		}
		hasAcceptEncoding = hasAcceptEncoding || lower == "accept-encoding"
		hasRange = hasRange || lower == "range"
		req.Header.Set(k, v)
	}
	if !hasAcceptEncoding && !hasRange && method != http.MethodHead && laneName != "events" {
		req.Header.Set("Accept-Encoding", "gzip")
	}

	var headerTimer *time.Timer
	var headerDone, timedOut atomic.Bool
	if spec.TimeoutMs > 0 {
		headerTimer = time.AfterFunc(time.Duration(spec.TimeoutMs)*time.Millisecond, func() {
			if headerDone.CompareAndSwap(false, true) {
				timedOut.Store(true)
				cancel()
			}
		})
	}
	resp, err := lane.RoundTrip(req)
	won := headerDone.CompareAndSwap(false, true)
	if headerTimer != nil {
		headerTimer.Stop()
	}
	if err != nil {
		if st.isCanceled() && !timedOut.Load() {
			return fail(momoDirectErrCanceled, context.Canceled)
		}
		return fail(classifyDirectError(err, timedOut.Load()), err)
	}
	if !won {
		_ = resp.Body.Close()
		return fail(momoDirectErrTimeout, context.DeadlineExceeded)
	}

	responseBody := resp.Body
	if strings.EqualFold(strings.TrimSpace(resp.Header.Get("Content-Encoding")), "gzip") && !resp.Uncompressed {
		responseBody = &momoGzipReadCloser{base: resp.Body}
	}
	if !st.attachBody(responseBody) {
		_ = responseBody.Close()
		return fail(momoDirectErrCanceled, context.Canceled)
	}

	ct := resp.Header.Get("Content-Type")
	if idx := strings.IndexByte(ct, ';'); idx >= 0 {
		ct = strings.TrimSpace(ct[:idx])
	}
	return id, momoDirectMeta{
		Status:      resp.StatusCode,
		ContentType: ct,
		RetryAfter:  resp.Header.Get("Retry-After"),
		Proto:       resp.Proto,
	}, 0, nil
}

func readDirectHTTPStream(streamID C.int, buf []byte) (int, C.int) {
	momoDirectStreams.mu.Lock()
	st := momoDirectStreams.m[streamID]
	momoDirectStreams.mu.Unlock()
	if st == nil {
		return 0, momoDirectErrBadHandle
	}
	body, cancel, idleTimeoutMs := st.currentBody()
	if body == nil {
		if st.isCanceled() {
			return 0, momoDirectErrCanceled
		}
		return 0, momoDirectErrBadHandle
	}
	if len(buf) == 0 {
		return 0, 0
	}
	var idleTimer *time.Timer
	var readDone atomic.Bool
	if idleTimeoutMs > 0 && cancel != nil {
		idleTimer = time.AfterFunc(time.Duration(idleTimeoutMs)*time.Millisecond, func() {
			if readDone.CompareAndSwap(false, true) {
				st.idleTimedOut.Store(true)
				cancel()
			}
		})
	}
	n, err := body.Read(buf)
	_ = readDone.CompareAndSwap(false, true)
	if idleTimer != nil {
		idleTimer.Stop()
	}
	if n > 0 {
		return n, 0
	}
	if err == nil || err == io.EOF {
		return 0, 0
	}
	if st.idleTimedOut.Load() {
		return 0, momoDirectErrTimeout
	}
	if st.isCanceled() {
		return 0, momoDirectErrCanceled
	}
	return 0, classifyDirectError(err, false)
}

func closeDirectHTTPStream(streamID C.int) C.int {
	momoDirectStreams.mu.Lock()
	st := momoDirectStreams.m[streamID]
	delete(momoDirectStreams.m, streamID)
	momoDirectStreams.mu.Unlock()
	if st != nil {
		st.close()
	}
	return 0
}

//export TsnetMoMoStreamAlloc
func TsnetMoMoStreamAlloc(sd C.int) C.int {
	if getServer(sd) == nil {
		return momoDirectErrBadHandle
	}
	return allocDirectHTTPStream(sd)
}

var momoAsyncReadBufPool = sync.Pool{
	New: func() any {
		b := make([]byte, 64*1024)
		return &b
	},
}

// momoCallbackQueue runs async C FFI completion callbacks on a tiny fixed pool of goroutines
// so concurrent stream bursts never trigger unbounded Go OS thread creation inside cgo on iOS.
type momoCallbackQueue struct {
	workers int
	once    sync.Once
	mu      sync.Mutex
	cond    *sync.Cond
	pending []func()
	head    int
}

func newMoMoCallbackQueue(workers int) *momoCallbackQueue {
	q := &momoCallbackQueue{workers: max(1, workers)}
	q.cond = sync.NewCond(&q.mu)
	return q
}

func (q *momoCallbackQueue) worker() {
	for {
		q.mu.Lock()
		for q.head >= len(q.pending) {
			q.cond.Wait()
		}
		fn := q.pending[q.head]
		q.pending[q.head] = nil
		q.head++
		if q.head >= len(q.pending) {
			q.pending, q.head = q.pending[:0], 0
		} else if q.head >= 64 && q.head*2 >= len(q.pending) {
			n := copy(q.pending, q.pending[q.head:])
			clear(q.pending[n:])
			q.pending, q.head = q.pending[:n], 0
		}
		q.mu.Unlock()
		if fn != nil {
			fn()
		}
	}
}

func (q *momoCallbackQueue) enqueue(fn func()) {
	if fn == nil {
		return
	}
	q.once.Do(func() {
		for i := 0; i < q.workers; i++ {
			go q.worker()
		}
	})
	q.mu.Lock()
	q.pending = append(q.pending, fn)
	q.cond.Signal()
	q.mu.Unlock()
}

var momoAsyncCallbacks = newMoMoCallbackQueue(momoAsyncCallbackWorker)

func clampAsyncReadBytes(maxBytes uint64) int {
	if maxBytes > momoMaxAsyncReadBytes {
		return momoMaxAsyncReadBytes
	}
	return int(maxBytes)
}

func validDirectBodyLen(bodyLen uint64, hasPtr bool) bool {
	return bodyLen <= math.MaxInt32 && (bodyLen == 0 || hasPtr)
}

func runAsyncDirectStreamOpen(sd C.int, preallocID C.int, spec momoDirectReq, bodyBytes []byte, cb func(result int, metaJSON []byte)) {
	s := getServer(sd)
	if s == nil {
		if preallocID > 0 {
			closeDirectHTTPStream(preallocID)
		}
		cb(int(momoDirectErrBadHandle), nil)
		return
	}
	bridge, err := getOrCreateClientBridge(sd, s)
	if err != nil {
		if preallocID > 0 {
			closeDirectHTTPStream(preallocID)
		}
		s.recErr(err)
		cb(int(momoDirectErrGeneric), nil)
		return
	}
	id, meta, code, openErr := openDirectHTTPStreamWithID(sd, preallocID, bridge, spec, bodyBytes)
	if openErr != nil {
		s.recErr(openErr)
		cb(int(code), nil)
		return
	}
	encoded, err := json.Marshal(meta)
	if err != nil {
		closeDirectHTTPStream(id)
		s.recErr(err)
		cb(int(momoDirectErrGeneric), nil)
		return
	}
	cb(int(id), encoded)
}

//export TsnetMoMoStreamOpenAsync
func TsnetMoMoStreamOpenAsync(sd C.int, preallocID C.int, reqJSON *C.char, body *C.uchar, bodyLen C.size_t, ctx unsafe.Pointer, cb unsafe.Pointer) {
	if cb == nil {
		if preallocID > 0 {
			closeDirectHTTPStream(preallocID)
		}
		return
	}
	var spec momoDirectReq
	if reqJSON == nil || !validDirectBodyLen(uint64(bodyLen), body != nil) || json.Unmarshal([]byte(C.GoString(reqJSON)), &spec) != nil {
		if preallocID > 0 {
			closeDirectHTTPStream(preallocID)
		}
		C.momo_invoke_stream_open_cb(cb, ctx, momoDirectErrInvalid, nil)
		return
	}
	var bodyBytes []byte
	if bodyLen > 0 {
		bodyBytes = C.GoBytes(unsafe.Pointer(body), C.int(bodyLen))
	}
	// Apply lane reset synchronously before spawning the dial goroutine so concurrent
	// requests on the same lane always dial on the fresh lane state instead of racing reset().
	if spec.ResetLane {
		laneName := strings.ToLower(strings.TrimSpace(spec.Lane))
		if s := getServer(sd); s != nil {
			if bridge, err := getOrCreateClientBridge(sd, s); err == nil {
				lane := bridge.lanes[laneName]
				if lane == nil {
					lane = bridge.lanes["bulk"]
				}
				lane.reset()
			}
		}
		spec.ResetLane = false
	}
	go runAsyncDirectStreamOpen(sd, preallocID, spec, bodyBytes, func(result int, metaJSON []byte) {
		momoAsyncCallbacks.enqueue(func() {
			var metaPtr *C.char
			if result > 0 && len(metaJSON) > 0 {
				metaPtr = C.CString(string(metaJSON))
			}
			C.momo_invoke_stream_open_cb(cb, ctx, C.int(result), metaPtr)
		})
	})
}

//export TsnetMoMoStreamReadAsync
func TsnetMoMoStreamReadAsync(streamID C.int, maxBytes C.size_t, ctx unsafe.Pointer, cb unsafe.Pointer) {
	if cb == nil {
		return
	}
	if maxBytes == 0 {
		C.momo_invoke_stream_read_cb(cb, ctx, momoDirectErrInvalid, nil)
		return
	}
	capLen := clampAsyncReadBytes(uint64(maxBytes))
	go func() {
		var pooled *[]byte
		var buf []byte
		if capLen <= 64*1024 {
			pooled = momoAsyncReadBufPool.Get().(*[]byte)
			buf = (*pooled)[:capLen]
		} else {
			buf = make([]byte, capLen)
		}
		n, code := readDirectHTTPStream(streamID, buf)
		var chunk []byte
		if code == 0 && n > 0 {
			if pooled != nil {
				chunk = make([]byte, n)
				copy(chunk, buf[:n])
			} else {
				chunk = buf[:n]
			}
		}
		if pooled != nil {
			momoAsyncReadBufPool.Put(pooled)
		}
		momoAsyncCallbacks.enqueue(func() {
			var outPtr *C.uchar
			result := code
			if code == 0 && len(chunk) > 0 {
				outPtr = (*C.uchar)(C.CBytes(chunk))
				if outPtr == nil {
					result = momoDirectErrGeneric
				} else {
					result = C.int(len(chunk))
				}
			}
			C.momo_invoke_stream_read_cb(cb, ctx, result, outPtr)
		})
	}()
}

//export TsnetMoMoStreamClose
func TsnetMoMoStreamClose(streamID C.int) C.int {
	return closeDirectHTTPStream(streamID)
}
