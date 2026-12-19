//! The Streams Standard (https://streams.spec.whatwg.org/), written in
//! the language it serves, from the spec's algorithms: `ReadableStream`
//! with its default and byte controllers and both readers, `tee`,
//! `pipeTo`/`pipeThrough`, async iteration and `from`;
//! `WritableStream` and its writer; `TransformStream`; the two queuing
//! strategies; the Encoding Standard's `TextEncoderStream` and
//! `TextDecoderStream` (§5 there); and the Compression Standard's two
//! streams over the page's whole-buffer natives, when it has them.
//!
//! `source` is a script whose value is a function of the global object:
//! the page calls it the first time a script touches one of these names
//! (the source is paid only then). It defines the interfaces on the
//! global and returns the helpers Fetch's body needs: `fromBytes`,
//! `readAll`, `isDisturbed`, `isLocked`.
//!
//! Each abstract operation is named as the spec names it (the
//! controllers' prefixes shortened: RSDC for
//! ReadableStreamDefaultController, RBSC for ReadableByteStreamController,
//! WSDC, TSDC), and each object's internal slots are a record held in a
//! WeakMap, by the spec's slot names, so no page sees a `_field`. The
//! promises the spec marks handled are marked here too: the page logs
//! unhandled rejections, and stream internals must not add to them.
//! What is left out: transferring streams between realms (no
//! `postMessage` of a stream), and incremental compression (the natives
//! take a whole buffer, so a compression stream emits at `flush`).
const std = @import("std");
const js = @import("../js.zig");
const Vm = js.vm.Vm;
const Value = js.value.Value;

pub const source =
    \\(function (g) {
    \\  'use strict';
    \\  // Every public object's internal slots live in a record kept in R,
    \\  // keyed by the object; `k` names its interface. Nothing internal is a
    \\  // property of a page-visible object.
    \\  var R = new WeakMap();
    \\  var P = Promise, pThen = P.prototype.then, pRes = P.resolve, pRej = P.reject;
    \\  var noop = function () {};
    \\  var def = function (o, k, v) { Object.defineProperty(o, k, { value: v, writable: true, configurable: true, enumerable: false }); };
    \\  var TE = function (m) { return new TypeError(m); };
    \\  var RE = function (m) { return new RangeError(m); };
    \\  var rec = function (o, k) { var r = (typeof o === 'object' || typeof o === 'function') && o !== null ? R.get(o) : undefined; if (r === undefined || r.k !== k) throw TE('Illegal invocation'); return r; };
    \\  var is = function (o, k) { var r = (typeof o === 'object' || typeof o === 'function') && o !== null ? R.get(o) : undefined; return r !== undefined && r.k === k; };
    \\  var mk = function (C, r) { var o = Object.create(C.prototype); R.set(o, r); r.o = o; return o; };
    \\  var illegal = function () { throw TE('Illegal constructor'); };
    \\  // Promises (the spec's "a new promise", "resolve", "upon fulfillment").
    \\  var D = function () { var d = { pending: true, res: null, rej: null, promise: null }; d.promise = new P(function (a, b) { d.res = a; d.rej = b; }); return d; };
    \\  var dRes = function (d, v) { if (d.pending) { d.pending = false; d.res(v); } };
    \\  var dRej = function (d, e) { if (d.pending) { d.pending = false; d.rej(e); } };
    \\  var handled = function (p) { pThen.call(p, undefined, noop); return p; };
    \\  var dRejected = function (e) { var d = D(); dRej(d, e); handled(d.promise); return d; };
    \\  var dResolved = function (v) { var d = D(); dRes(d, v); return d; };
    \\  var resolved = function (v) { return pRes.call(P, v); };
    \\  var rejected = function (e) { return pRej.call(P, e); };
    \\  var then = function (p, f, r) { return pThen.call(p, f, r); };
    \\  var upon = function (p, f, r) { handled(pThen.call(p, f, r)); };
    \\  var micro = function (f) { pThen.call(resolved(undefined), f); };
    \\  var promiseCall = function (f, t, args) { try { return resolved(f.apply(t, args)); } catch (e) { return rejected(e); } };
    \\  var all = function (ps) { return P.all(ps); };
    \\  // A queue with a head index: O(1) shift without moving the array.
    \\  var Q = function () { return { a: [], h: 0 }; };
    \\  var qLen = function (q) { return q.a.length - q.h; };
    \\  var qPush = function (q, v) { q.a.push(v); };
    \\  var qPeek = function (q) { return q.a[q.h]; };
    \\  var qShift = function (q) { var v = q.a[q.h]; q.a[q.h++] = undefined; if (q.h === q.a.length) { q.a = []; q.h = 0; } else if (q.h > 64 && q.h * 2 > q.a.length) { q.a = q.a.slice(q.h); q.h = 0; } return v; };
    \\  var qDrain = function (q) { return q.a.slice(q.h); };
    \\  var AIP = Object.getPrototypeOf(Object.getPrototypeOf(async function* () {}).prototype);
    \\  var taTag = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(Uint8Array.prototype), Symbol.toStringTag).get;
    \\  var isView = ArrayBuffer.isView;
    \\  var detached = function (b) { return b.detached === true; };
    \\  var transfer = function (b) { if (detached(b)) throw TE('detached buffer'); return b.transfer(); };
    \\  var copyBytes = function (dst, dOff, src, sOff, n) { new Uint8Array(dst, dOff, n).set(new Uint8Array(src, sOff, n)); };
    \\  var cloneAsU8 = function (v) { return new Uint8Array(v.buffer.slice(v.byteOffset, v.byteOffset + v.byteLength)); };
    \\  var tag = function (C, name) { Object.defineProperty(C.prototype, Symbol.toStringTag, { value: name, configurable: true }); };
    \\  var enforceRange = function (v) { var x = Number(v); if (x !== x || x === Infinity || x === -Infinity) throw TE('not a finite number'); x = Math.trunc(x); if (x < 0 || x > 9007199254740991) throw TE('out of range'); return x; };
    \\  var callable = function (f, n) { if (f !== undefined && typeof f !== 'function') throw TE(n + ' is not a function'); return f; };
    \\  var dict = function (o) { if (o === undefined || o === null) return {}; if (typeof o !== 'object' && typeof o !== 'function') throw TE('not a dictionary'); return o; };
    \\  var abortError = function () { return typeof g.DOMException === 'function' ? new g.DOMException('The operation was aborted.', 'AbortError') : Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' }); };
    \\
    \\  // §8.1 Queue-with-sizes.
    \\  var DequeueValue = function (c) { var pair = qShift(c.queue); c.queueTotalSize -= pair.size; if (c.queueTotalSize < 0) c.queueTotalSize = 0; return pair.value; };
    \\  var EnqueueValueWithSize = function (c, value, size) {
    \\    if (typeof size !== 'number' || size !== size || size < 0) throw RE('size must be a non-negative number');
    \\    if (size === Infinity) throw RE('size must be finite');
    \\    qPush(c.queue, { value: value, size: size }); c.queueTotalSize += size;
    \\  };
    \\  var PeekQueueValue = function (c) { return qPeek(c.queue).value; };
    \\  var ResetQueue = function (c) { c.queue = Q(); c.queueTotalSize = 0; };
    \\
    \\  // §7.4 Queuing strategy abstract operations.
    \\  var toStrategy = function (s) {
    \\    s = dict(s); var h = s.highWaterMark, size = s.size;
    \\    return { highWaterMark: h === undefined ? undefined : Number(h), size: callable(size, 'size') };
    \\  };
    \\  var ExtractHighWaterMark = function (s, dflt) { var h = s.highWaterMark; if (h === undefined) return dflt; if (h !== h || h < 0) throw RE('invalid highWaterMark'); return h; };
    \\  var ExtractSizeAlgorithm = function (s) { var f = s.size; if (f === undefined) return function () { return 1; }; return function (chunk) { return f.call(undefined, chunk); }; };
    \\
    \\  // ---------------------------------------------------------------- §4 ReadableStream
    \\  var InitializeReadableStream = function (s) { s.state = 'readable'; s.reader = undefined; s.storedError = undefined; s.disturbed = false; s.controller = undefined; return s; };
    \\  var newStream = function () { return InitializeReadableStream({ k: 'RS' }); };
    \\  var IsReadableStreamLocked = function (s) { return s.reader !== undefined; };
    \\  // §4.9.1 CreateReadableStream / CreateReadableByteStream.
    \\  var CreateReadableStream = function (start, pull, cancel, hwm, size) {
    \\    var s = newStream(); mk(ReadableStream, s);
    \\    var c = { k: 'RSDC' }; mk(ReadableStreamDefaultController, c);
    \\    SetUpReadableStreamDefaultController(s, c, start, pull, cancel, hwm === undefined ? 1 : hwm, size || function () { return 1; });
    \\    return s;
    \\  };
    \\  var CreateReadableByteStream = function (start, pull, cancel) {
    \\    var s = newStream(); mk(ReadableStream, s);
    \\    var c = { k: 'RBSC' }; mk(ReadableByteStreamController, c);
    \\    SetUpReadableByteStreamController(s, c, start, pull, cancel, 0, undefined);
    \\    return s;
    \\  };
    \\  var AcquireReadableStreamDefaultReader = function (s) { var r = { k: 'RSDR' }; mk(ReadableStreamDefaultReader, r); SetUpReadableStreamDefaultReader(r, s); return r; };
    \\  var AcquireReadableStreamBYOBReader = function (s) { var r = { k: 'RSBR' }; mk(ReadableStreamBYOBReader, r); SetUpReadableStreamBYOBReader(r, s); return r; };
    \\
    \\  // §4.9.4 Interfacing with controllers.
    \\  var ReadableStreamAddReadIntoRequest = function (s, req) { qPush(s.reader.readIntoRequests, req); };
    \\  var ReadableStreamAddReadRequest = function (s, req) { qPush(s.reader.readRequests, req); };
    \\  var ReadableStreamCancel = function (s, reason) {
    \\    s.disturbed = true;
    \\    if (s.state === 'closed') return resolved(undefined);
    \\    if (s.state === 'errored') return rejected(s.storedError);
    \\    ReadableStreamClose(s);
    \\    var reader = s.reader;
    \\    if (reader !== undefined && reader.k === 'RSBR') {
    \\      var reqs = qDrain(reader.readIntoRequests); reader.readIntoRequests = Q();
    \\      for (var i = 0; i < reqs.length; i++) reqs[i].close(undefined);
    \\    }
    \\    return then(s.controller.cancelSteps(reason), noop);
    \\  };
    \\  var ReadableStreamClose = function (s) {
    \\    s.state = 'closed';
    \\    var reader = s.reader;
    \\    if (reader === undefined) return;
    \\    dRes(reader.closed, undefined);
    \\    if (reader.k === 'RSDR') {
    \\      var reqs = qDrain(reader.readRequests); reader.readRequests = Q();
    \\      for (var i = 0; i < reqs.length; i++) reqs[i].close();
    \\    }
    \\  };
    \\  var ReadableStreamError = function (s, e) {
    \\    s.state = 'errored'; s.storedError = e;
    \\    var reader = s.reader;
    \\    if (reader === undefined) return;
    \\    dRej(reader.closed, e); handled(reader.closed.promise);
    \\    if (reader.k === 'RSDR') ReadableStreamDefaultReaderErrorReadRequests(reader, e);
    \\    else ReadableStreamBYOBReaderErrorReadIntoRequests(reader, e);
    \\  };
    \\  var ReadableStreamFulfillReadIntoRequest = function (s, chunk, done) { var req = qShift(s.reader.readIntoRequests); if (done) req.close(chunk); else req.chunk(chunk); };
    \\  var ReadableStreamFulfillReadRequest = function (s, chunk, done) { var req = qShift(s.reader.readRequests); if (done) req.close(); else req.chunk(chunk); };
    \\  var ReadableStreamGetNumReadIntoRequests = function (s) { return qLen(s.reader.readIntoRequests); };
    \\  var ReadableStreamGetNumReadRequests = function (s) { return qLen(s.reader.readRequests); };
    \\  var ReadableStreamHasBYOBReader = function (s) { return s.reader !== undefined && s.reader.k === 'RSBR'; };
    \\  var ReadableStreamHasDefaultReader = function (s) { return s.reader !== undefined && s.reader.k === 'RSDR'; };
    \\
    \\  // §4.9.5 Readers.
    \\  var ReadableStreamReaderGenericCancel = function (r, reason) { return ReadableStreamCancel(r.stream, reason); };
    \\  var ReadableStreamReaderGenericInitialize = function (r, s) {
    \\    r.stream = s; s.reader = r;
    \\    if (s.state === 'readable') r.closed = D();
    \\    else if (s.state === 'closed') r.closed = dResolved(undefined);
    \\    else r.closed = dRejected(s.storedError);
    \\  };
    \\  var ReadableStreamReaderGenericRelease = function (r) {
    \\    var s = r.stream;
    \\    var e = TE('the reader was released');
    \\    if (s.state === 'readable') dRej(r.closed, e); else r.closed = dRejected(e);
    \\    handled(r.closed.promise);
    \\    s.controller.releaseSteps();
    \\    s.reader = undefined; r.stream = undefined;
    \\  };
    \\  var ReadableStreamBYOBReaderErrorReadIntoRequests = function (r, e) {
    \\    var reqs = qDrain(r.readIntoRequests); r.readIntoRequests = Q();
    \\    for (var i = 0; i < reqs.length; i++) reqs[i].error(e);
    \\  };
    \\  var ReadableStreamBYOBReaderRead = function (r, view, min, req) {
    \\    var s = r.stream; s.disturbed = true;
    \\    if (s.state === 'errored') req.error(s.storedError);
    \\    else ReadableByteStreamControllerPullInto(s.controller, view, min, req);
    \\  };
    \\  var ReadableStreamBYOBReaderRelease = function (r) { ReadableStreamReaderGenericRelease(r); ReadableStreamBYOBReaderErrorReadIntoRequests(r, TE('the reader was released')); };
    \\  var ReadableStreamDefaultReaderErrorReadRequests = function (r, e) {
    \\    var reqs = qDrain(r.readRequests); r.readRequests = Q();
    \\    for (var i = 0; i < reqs.length; i++) reqs[i].error(e);
    \\  };
    \\  var ReadableStreamDefaultReaderRead = function (r, req) {
    \\    var s = r.stream; s.disturbed = true;
    \\    if (s.state === 'closed') req.close();
    \\    else if (s.state === 'errored') req.error(s.storedError);
    \\    else s.controller.pullSteps(req);
    \\  };
    \\  var ReadableStreamDefaultReaderRelease = function (r) { ReadableStreamReaderGenericRelease(r); ReadableStreamDefaultReaderErrorReadRequests(r, TE('the reader was released')); };
    \\  var SetUpReadableStreamBYOBReader = function (r, s) {
    \\    if (IsReadableStreamLocked(s)) throw TE('the stream is locked');
    \\    if (s.controller.k !== 'RBSC') throw TE('not a byte stream');
    \\    ReadableStreamReaderGenericInitialize(r, s); r.readIntoRequests = Q();
    \\  };
    \\  var SetUpReadableStreamDefaultReader = function (r, s) {
    \\    if (IsReadableStreamLocked(s)) throw TE('the stream is locked');
    \\    ReadableStreamReaderGenericInitialize(r, s); r.readRequests = Q();
    \\  };
    \\
    \\  // §4.9.6 Default controllers.
    \\  var RSDCCallPullIfNeeded = function (c) {
    \\    if (!RSDCShouldCallPull(c)) return;
    \\    if (c.pulling) { c.pullAgain = true; return; }
    \\    c.pulling = true;
    \\    upon(c.pullAlgorithm(), function () { c.pulling = false; if (c.pullAgain) { c.pullAgain = false; RSDCCallPullIfNeeded(c); } }, function (e) { RSDCError(c, e); });
    \\  };
    \\  var RSDCShouldCallPull = function (c) {
    \\    var s = c.stream;
    \\    if (!RSDCCanCloseOrEnqueue(c) || !c.started) return false;
    \\    if (IsReadableStreamLocked(s) && ReadableStreamGetNumReadRequests(s) > 0) return true;
    \\    return RSDCGetDesiredSize(c) > 0;
    \\  };
    \\  var RSDCClearAlgorithms = function (c) { c.pullAlgorithm = undefined; c.cancelAlgorithm = undefined; c.strategySizeAlgorithm = undefined; };
    \\  var RSDCClose = function (c) {
    \\    if (!RSDCCanCloseOrEnqueue(c)) return;
    \\    c.closeRequested = true;
    \\    if (qLen(c.queue) === 0) { RSDCClearAlgorithms(c); ReadableStreamClose(c.stream); }
    \\  };
    \\  var RSDCEnqueue = function (c, chunk) {
    \\    if (!RSDCCanCloseOrEnqueue(c)) return;
    \\    var s = c.stream;
    \\    if (IsReadableStreamLocked(s) && ReadableStreamGetNumReadRequests(s) > 0) ReadableStreamFulfillReadRequest(s, chunk, false);
    \\    else {
    \\      var size;
    \\      try { size = c.strategySizeAlgorithm(chunk); EnqueueValueWithSize(c, chunk, size); } catch (e) { RSDCError(c, e); throw e; }
    \\    }
    \\    RSDCCallPullIfNeeded(c);
    \\  };
    \\  var RSDCError = function (c, e) {
    \\    var s = c.stream;
    \\    if (s.state !== 'readable') return;
    \\    ResetQueue(c); RSDCClearAlgorithms(c); ReadableStreamError(s, e);
    \\  };
    \\  var RSDCGetDesiredSize = function (c) { var st = c.stream.state; if (st === 'errored') return null; if (st === 'closed') return 0; return c.strategyHWM - c.queueTotalSize; };
    \\  var RSDCHasBackpressure = function (c) { return !RSDCShouldCallPull(c); };
    \\  var RSDCCanCloseOrEnqueue = function (c) { return !c.closeRequested && c.stream.state === 'readable'; };
    \\  var RSDCCancelSteps = function (reason) { ResetQueue(this); var result = this.cancelAlgorithm(reason); RSDCClearAlgorithms(this); return result; };
    \\  var RSDCPullSteps = function (req) {
    \\    var c = this, s = c.stream;
    \\    if (qLen(c.queue) > 0) {
    \\      var chunk = DequeueValue(c);
    \\      if (c.closeRequested && qLen(c.queue) === 0) { RSDCClearAlgorithms(c); ReadableStreamClose(s); } else RSDCCallPullIfNeeded(c);
    \\      req.chunk(chunk);
    \\    } else { ReadableStreamAddReadRequest(s, req); RSDCCallPullIfNeeded(c); }
    \\  };
    \\  var SetUpReadableStreamDefaultController = function (s, c, start, pull, cancel, hwm, size) {
    \\    c.stream = s; ResetQueue(c);
    \\    c.started = false; c.closeRequested = false; c.pullAgain = false; c.pulling = false;
    \\    c.strategySizeAlgorithm = size; c.strategyHWM = hwm; c.pullAlgorithm = pull; c.cancelAlgorithm = cancel;
    \\    c.cancelSteps = RSDCCancelSteps; c.pullSteps = RSDCPullSteps; c.releaseSteps = noop;
    \\    s.controller = c;
    \\    var startResult = start();
    \\    upon(resolved(startResult), function () { c.started = true; RSDCCallPullIfNeeded(c); }, function (r) { RSDCError(c, r); });
    \\  };
    \\  var SetUpReadableStreamDefaultControllerFromUnderlyingSource = function (s, src, us, hwm, size) {
    \\    var c = { k: 'RSDC' }; mk(ReadableStreamDefaultController, c);
    \\    var start = us.start ? function () { return us.start.call(src, c.o); } : noop;
    \\    var pull = us.pull ? function () { return promiseCall(us.pull, src, [c.o]); } : function () { return resolved(undefined); };
    \\    var cancel = us.cancel ? function (r) { return promiseCall(us.cancel, src, [r]); } : function () { return resolved(undefined); };
    \\    SetUpReadableStreamDefaultController(s, c, start, pull, cancel, hwm, size);
    \\  };
    \\
    \\  // §4.9.7 Byte stream controllers.
    \\  var RBSCCallPullIfNeeded = function (c) {
    \\    if (!RBSCShouldCallPull(c)) return;
    \\    if (c.pulling) { c.pullAgain = true; return; }
    \\    c.pulling = true;
    \\    upon(c.pullAlgorithm(), function () { c.pulling = false; if (c.pullAgain) { c.pullAgain = false; RBSCCallPullIfNeeded(c); } }, function (e) { RBSCError(c, e); });
    \\  };
    \\  var RBSCClearAlgorithms = function (c) { c.pullAlgorithm = undefined; c.cancelAlgorithm = undefined; };
    \\  var RBSCClearPendingPullIntos = function (c) { RBSCInvalidateBYOBRequest(c); c.pendingPullIntos = []; };
    \\  var RBSCClose = function (c) {
    \\    var s = c.stream;
    \\    if (c.closeRequested || s.state !== 'readable') return;
    \\    if (c.queueTotalSize > 0) { c.closeRequested = true; return; }
    \\    if (c.pendingPullIntos.length > 0) {
    \\      var first = c.pendingPullIntos[0];
    \\      if (first.bytesFilled % first.elementSize !== 0) { var e = TE('a partial element is pending at close'); RBSCError(c, e); throw e; }
    \\    }
    \\    RBSCClearAlgorithms(c); ReadableStreamClose(s);
    \\  };
    \\  var RBSCCommitPullIntoDescriptor = function (s, pid) {
    \\    var done = false;
    \\    if (s.state === 'closed') done = true;
    \\    var filled = RBSCConvertPullIntoDescriptor(pid);
    \\    if (pid.readerType === 'default') ReadableStreamFulfillReadRequest(s, filled, done);
    \\    else ReadableStreamFulfillReadIntoRequest(s, filled, done);
    \\  };
    \\  var RBSCConvertPullIntoDescriptor = function (pid) {
    \\    var buffer = transfer(pid.buffer);
    \\    return new pid.viewConstructor(buffer, pid.byteOffset, pid.bytesFilled / pid.elementSize);
    \\  };
    \\  var RBSCEnqueue = function (c, chunk) {
    \\    var s = c.stream;
    \\    if (c.closeRequested || s.state !== 'readable') return;
    \\    var buffer = chunk.buffer, byteOffset = chunk.byteOffset, byteLength = chunk.byteLength;
    \\    if (detached(buffer)) throw TE('the chunk\'s buffer is detached');
    \\    var tb = transfer(buffer);
    \\    if (c.pendingPullIntos.length > 0) {
    \\      var first = c.pendingPullIntos[0];
    \\      if (detached(first.buffer)) throw TE('the BYOB request\'s buffer is detached');
    \\      RBSCInvalidateBYOBRequest(c);
    \\      first.buffer = transfer(first.buffer);
    \\      if (first.readerType === 'none') RBSCEnqueueDetachedPullIntoToQueue(c, first);
    \\    }
    \\    if (ReadableStreamHasDefaultReader(s)) {
    \\      RBSCProcessReadRequestsUsingQueue(c);
    \\      if (ReadableStreamGetNumReadRequests(s) === 0) RBSCEnqueueChunkToQueue(c, tb, byteOffset, byteLength);
    \\      else {
    \\        if (c.pendingPullIntos.length > 0) RBSCShiftPendingPullInto(c);
    \\        ReadableStreamFulfillReadRequest(s, new Uint8Array(tb, byteOffset, byteLength), false);
    \\      }
    \\    } else if (ReadableStreamHasBYOBReader(s)) {
    \\      RBSCEnqueueChunkToQueue(c, tb, byteOffset, byteLength);
    \\      var filled = RBSCProcessPullIntoDescriptorsUsingQueue(c);
    \\      for (var i = 0; i < filled.length; i++) RBSCCommitPullIntoDescriptor(s, filled[i]);
    \\    } else RBSCEnqueueChunkToQueue(c, tb, byteOffset, byteLength);
    \\    RBSCCallPullIfNeeded(c);
    \\  };
    \\  var RBSCEnqueueChunkToQueue = function (c, buffer, byteOffset, byteLength) { qPush(c.queue, { buffer: buffer, byteOffset: byteOffset, byteLength: byteLength }); c.queueTotalSize += byteLength; };
    \\  var RBSCEnqueueClonedChunkToQueue = function (c, buffer, byteOffset, byteLength) {
    \\    var clone;
    \\    try { clone = buffer.slice(byteOffset, byteOffset + byteLength); } catch (e) { RBSCError(c, e); throw e; }
    \\    RBSCEnqueueChunkToQueue(c, clone, 0, byteLength);
    \\  };
    \\  var RBSCEnqueueDetachedPullIntoToQueue = function (c, pid) {
    \\    if (pid.bytesFilled > 0) RBSCEnqueueClonedChunkToQueue(c, pid.buffer, pid.byteOffset, pid.bytesFilled);
    \\    RBSCShiftPendingPullInto(c);
    \\  };
    \\  var RBSCFillPullIntoDescriptorFromQueue = function (c, pid) {
    \\    var maxBytesToCopy = Math.min(c.queueTotalSize, pid.byteLength - pid.bytesFilled);
    \\    var maxBytesFilled = pid.bytesFilled + maxBytesToCopy;
    \\    var remaining = maxBytesToCopy, ready = false;
    \\    var maxAlignedBytes = maxBytesFilled - maxBytesFilled % pid.elementSize;
    \\    if (maxAlignedBytes >= pid.minimumFill) { remaining = maxAlignedBytes - pid.bytesFilled; ready = true; }
    \\    while (remaining > 0) {
    \\      var head = qPeek(c.queue);
    \\      var n = Math.min(remaining, head.byteLength);
    \\      copyBytes(pid.buffer, pid.byteOffset + pid.bytesFilled, head.buffer, head.byteOffset, n);
    \\      if (head.byteLength === n) qShift(c.queue); else { head.byteOffset += n; head.byteLength -= n; }
    \\      c.queueTotalSize -= n;
    \\      RBSCFillHeadPullIntoDescriptor(c, n, pid);
    \\      remaining -= n;
    \\    }
    \\    return ready;
    \\  };
    \\  var RBSCFillReadRequestFromQueue = function (c, req) {
    \\    var entry = qShift(c.queue);
    \\    c.queueTotalSize -= entry.byteLength;
    \\    RBSCHandleQueueDrain(c);
    \\    req.chunk(new Uint8Array(entry.buffer, entry.byteOffset, entry.byteLength));
    \\  };
    \\  var RBSCGetBYOBRequest = function (c) {
    \\    if (c.byobRequest === null && c.pendingPullIntos.length > 0) {
    \\      var first = c.pendingPullIntos[0];
    \\      var br = { k: 'BYOBReq', controller: c, view: new Uint8Array(first.buffer, first.byteOffset + first.bytesFilled, first.byteLength - first.bytesFilled) };
    \\      mk(ReadableStreamBYOBRequest, br);
    \\      c.byobRequest = br;
    \\    }
    \\    return c.byobRequest;
    \\  };
    \\  var RBSCGetDesiredSize = function (c) { var st = c.stream.state; if (st === 'errored') return null; if (st === 'closed') return 0; return c.strategyHWM - c.queueTotalSize; };
    \\  var RBSCHandleQueueDrain = function (c) {
    \\    if (c.queueTotalSize === 0 && c.closeRequested) { RBSCClearAlgorithms(c); ReadableStreamClose(c.stream); }
    \\    else RBSCCallPullIfNeeded(c);
    \\  };
    \\  var RBSCInvalidateBYOBRequest = function (c) {
    \\    if (c.byobRequest === null) return;
    \\    c.byobRequest.controller = undefined; c.byobRequest.view = null; c.byobRequest = null;
    \\  };
    \\  var RBSCProcessPullIntoDescriptorsUsingQueue = function (c) {
    \\    var filled = [];
    \\    while (c.pendingPullIntos.length > 0) {
    \\      if (c.queueTotalSize === 0) break;
    \\      var pid = c.pendingPullIntos[0];
    \\      if (RBSCFillPullIntoDescriptorFromQueue(c, pid)) { RBSCShiftPendingPullInto(c); filled.push(pid); }
    \\    }
    \\    return filled;
    \\  };
    \\  var RBSCProcessReadRequestsUsingQueue = function (c) {
    \\    var reader = c.stream.reader;
    \\    while (qLen(reader.readRequests) > 0) {
    \\      if (c.queueTotalSize === 0) return;
    \\      RBSCFillReadRequestFromQueue(c, qShift(reader.readRequests));
    \\    }
    \\  };
    \\  function ReadableByteStreamControllerPullInto(c, view, min, req) {
    \\    var s = c.stream, elementSize = 1, ctor = DataView;
    \\    var name = taTag.call(view);
    \\    if (name !== undefined) { ctor = g[name] || view.constructor; elementSize = ctor.BYTES_PER_ELEMENT; }
    \\    var minimumFill = min * elementSize;
    \\    var byteOffset = view.byteOffset, byteLength = view.byteLength, buffer;
    \\    try { buffer = transfer(view.buffer); } catch (e) { req.error(e); return; }
    \\    var pid = { buffer: buffer, bufferByteLength: buffer.byteLength, byteOffset: byteOffset, byteLength: byteLength, bytesFilled: 0, minimumFill: minimumFill, elementSize: elementSize, viewConstructor: ctor, readerType: 'byob' };
    \\    if (c.pendingPullIntos.length > 0) { c.pendingPullIntos.push(pid); ReadableStreamAddReadIntoRequest(s, req); return; }
    \\    if (s.state === 'closed') { req.close(new ctor(pid.buffer, pid.byteOffset, 0)); return; }
    \\    if (c.queueTotalSize > 0) {
    \\      if (RBSCFillPullIntoDescriptorFromQueue(c, pid)) {
    \\        var filled = RBSCConvertPullIntoDescriptor(pid);
    \\        RBSCHandleQueueDrain(c);
    \\        req.chunk(filled); return;
    \\      }
    \\      if (c.closeRequested) { var e = TE('the stream closed with a partial element'); RBSCError(c, e); req.error(e); return; }
    \\    }
    \\    c.pendingPullIntos.push(pid);
    \\    ReadableStreamAddReadIntoRequest(s, req);
    \\    RBSCCallPullIfNeeded(c);
    \\  }
    \\  var RBSCRespond = function (c, bytesWritten) {
    \\    var first = c.pendingPullIntos[0];
    \\    if (c.stream.state === 'closed') { if (bytesWritten !== 0) throw TE('bytesWritten must be 0 when the stream is closed'); }
    \\    else {
    \\      if (bytesWritten === 0) throw TE('bytesWritten must be greater than 0');
    \\      if (first.bytesFilled + bytesWritten > first.byteLength) throw RE('bytesWritten out of range');
    \\    }
    \\    first.buffer = transfer(first.buffer);
    \\    RBSCRespondInternal(c, bytesWritten);
    \\  };
    \\  var RBSCRespondInClosedState = function (c, first) {
    \\    if (first.readerType === 'none') RBSCShiftPendingPullInto(c);
    \\    var s = c.stream;
    \\    if (ReadableStreamHasBYOBReader(s)) {
    \\      while (ReadableStreamGetNumReadIntoRequests(s) > 0) RBSCCommitPullIntoDescriptor(s, RBSCShiftPendingPullInto(c));
    \\    }
    \\  };
    \\  var RBSCRespondInReadableState = function (c, bytesWritten, pid) {
    \\    var i, filled;
    \\    RBSCFillHeadPullIntoDescriptor(c, bytesWritten, pid);
    \\    if (pid.readerType === 'none') {
    \\      RBSCEnqueueDetachedPullIntoToQueue(c, pid);
    \\      filled = RBSCProcessPullIntoDescriptorsUsingQueue(c);
    \\      for (i = 0; i < filled.length; i++) RBSCCommitPullIntoDescriptor(c.stream, filled[i]);
    \\      return;
    \\    }
    \\    if (pid.bytesFilled < pid.minimumFill) return;
    \\    RBSCShiftPendingPullInto(c);
    \\    var rem = pid.bytesFilled % pid.elementSize;
    \\    if (rem > 0) { var end = pid.byteOffset + pid.bytesFilled; RBSCEnqueueClonedChunkToQueue(c, pid.buffer, end - rem, rem); }
    \\    pid.bytesFilled -= rem;
    \\    filled = RBSCProcessPullIntoDescriptorsUsingQueue(c);
    \\    RBSCCommitPullIntoDescriptor(c.stream, pid);
    \\    for (i = 0; i < filled.length; i++) RBSCCommitPullIntoDescriptor(c.stream, filled[i]);
    \\  };
    \\  var RBSCRespondInternal = function (c, bytesWritten) {
    \\    var first = c.pendingPullIntos[0];
    \\    RBSCInvalidateBYOBRequest(c);
    \\    if (c.stream.state === 'closed') RBSCRespondInClosedState(c, first);
    \\    else RBSCRespondInReadableState(c, bytesWritten, first);
    \\    RBSCCallPullIfNeeded(c);
    \\  };
    \\  var RBSCRespondWithNewView = function (c, view) {
    \\    var first = c.pendingPullIntos[0];
    \\    if (c.stream.state === 'closed') { if (view.byteLength !== 0) throw TE('the view must be empty when the stream is closed'); }
    \\    else if (view.byteLength === 0) throw TE('the view must not be empty');
    \\    if (first.byteOffset + first.bytesFilled !== view.byteOffset) throw RE('the view\'s offset does not match the request');
    \\    if (first.bufferByteLength !== view.buffer.byteLength) throw RE('the view\'s buffer does not match the request');
    \\    if (first.bytesFilled + view.byteLength > first.byteLength) throw RE('the view is too long');
    \\    var n = view.byteLength;
    \\    first.buffer = transfer(view.buffer);
    \\    RBSCRespondInternal(c, n);
    \\  };
    \\  var RBSCShiftPendingPullInto = function (c) { return c.pendingPullIntos.shift(); };
    \\  var RBSCShouldCallPull = function (c) {
    \\    var s = c.stream;
    \\    if (s.state !== 'readable' || c.closeRequested || !c.started) return false;
    \\    if (ReadableStreamHasDefaultReader(s) && ReadableStreamGetNumReadRequests(s) > 0) return true;
    \\    if (ReadableStreamHasBYOBReader(s) && ReadableStreamGetNumReadIntoRequests(s) > 0) return true;
    \\    return RBSCGetDesiredSize(c) > 0;
    \\  };
    \\  var RBSCError = function (c, e) {
    \\    var s = c.stream;
    \\    if (s.state !== 'readable') return;
    \\    RBSCClearPendingPullIntos(c); ResetQueue(c); RBSCClearAlgorithms(c); ReadableStreamError(s, e);
    \\  };
    \\  var RBSCFillHeadPullIntoDescriptor = function (c, size, pid) { pid.bytesFilled += size; };
    \\  var RBSCCancelSteps = function (reason) { RBSCClearPendingPullIntos(this); ResetQueue(this); var result = this.cancelAlgorithm(reason); RBSCClearAlgorithms(this); return result; };
    \\  var RBSCPullSteps = function (req) {
    \\    var c = this, s = c.stream;
    \\    if (c.queueTotalSize > 0) { RBSCFillReadRequestFromQueue(c, req); return; }
    \\    var n = c.autoAllocateChunkSize;
    \\    if (n !== undefined) {
    \\      var buffer;
    \\      try { buffer = new ArrayBuffer(n); } catch (e) { req.error(e); return; }
    \\      c.pendingPullIntos.push({ buffer: buffer, bufferByteLength: n, byteOffset: 0, byteLength: n, bytesFilled: 0, minimumFill: 1, elementSize: 1, viewConstructor: Uint8Array, readerType: 'default' });
    \\    }
    \\    ReadableStreamAddReadRequest(s, req);
    \\    RBSCCallPullIfNeeded(c);
    \\  };
    \\  var RBSCReleaseSteps = function () { if (this.pendingPullIntos.length > 0) { var first = this.pendingPullIntos[0]; first.readerType = 'none'; this.pendingPullIntos = [first]; } };
    \\  var SetUpReadableByteStreamController = function (s, c, start, pull, cancel, hwm, aacs) {
    \\    c.stream = s; c.pullAgain = false; c.pulling = false; c.byobRequest = null; ResetQueue(c);
    \\    c.closeRequested = false; c.started = false; c.strategyHWM = hwm; c.pullAlgorithm = pull; c.cancelAlgorithm = cancel;
    \\    c.autoAllocateChunkSize = aacs; c.pendingPullIntos = [];
    \\    c.cancelSteps = RBSCCancelSteps; c.pullSteps = RBSCPullSteps; c.releaseSteps = RBSCReleaseSteps;
    \\    s.controller = c;
    \\    var startResult = start();
    \\    upon(resolved(startResult), function () { c.started = true; RBSCCallPullIfNeeded(c); }, function (r) { RBSCError(c, r); });
    \\  };
    \\  var SetUpReadableByteStreamControllerFromUnderlyingSource = function (s, src, us, hwm) {
    \\    var c = { k: 'RBSC' }; mk(ReadableByteStreamController, c);
    \\    var start = us.start ? function () { return us.start.call(src, c.o); } : noop;
    \\    var pull = us.pull ? function () { return promiseCall(us.pull, src, [c.o]); } : function () { return resolved(undefined); };
    \\    var cancel = us.cancel ? function (r) { return promiseCall(us.cancel, src, [r]); } : function () { return resolved(undefined); };
    \\    var aacs = us.autoAllocateChunkSize;
    \\    if (aacs === 0) throw TE('autoAllocateChunkSize must be greater than 0');
    \\    SetUpReadableByteStreamController(s, c, start, pull, cancel, hwm, aacs);
    \\  };
    \\
    \\  // §4.9.1 ReadableStreamPipeTo.
    \\  var ReadableStreamPipeTo = function (source, dest, preventClose, preventAbort, preventCancel, signal) {
    \\    var reader = AcquireReadableStreamDefaultReader(source);
    \\    var writer = AcquireWritableStreamDefaultWriter(dest);
    \\    source.disturbed = true;
    \\    var shuttingDown = false, done = D(), currentWrite = resolved(undefined), abortAlgorithm;
    \\    var waitWrites = function () { var w = currentWrite; return then(w, function () { return w !== currentWrite ? waitWrites() : undefined; }); };
    \\    var finalize = function (isError, error) {
    \\      WritableStreamDefaultWriterRelease(writer);
    \\      ReadableStreamDefaultReaderRelease(reader);
    \\      if (signal !== undefined) signal.removeEventListener('abort', abortAlgorithm);
    \\      if (isError) dRej(done, error); else dRes(done, undefined);
    \\    };
    \\    var shutdownWithAction = function (action, isError, error) {
    \\      if (shuttingDown) return;
    \\      shuttingDown = true;
    \\      var go = function () { upon(action(), function () { finalize(isError, error); }, function (e) { finalize(true, e); }); };
    \\      if (dest.state === 'writable' && !WritableStreamCloseQueuedOrInFlight(dest)) upon(waitWrites(), go); else go();
    \\    };
    \\    var shutdown = function (isError, error) {
    \\      if (shuttingDown) return;
    \\      shuttingDown = true;
    \\      if (dest.state === 'writable' && !WritableStreamCloseQueuedOrInFlight(dest)) upon(waitWrites(), function () { finalize(isError, error); });
    \\      else finalize(isError, error);
    \\    };
    \\    if (signal !== undefined) {
    \\      abortAlgorithm = function () {
    \\        var error = signal.reason === undefined ? abortError() : signal.reason;
    \\        shutdownWithAction(function () {
    \\          var actions = [];
    \\          if (!preventAbort) actions.push(dest.state === 'writable' ? WritableStreamAbort(dest, error) : resolved(undefined));
    \\          if (!preventCancel) actions.push(source.state === 'readable' ? ReadableStreamCancel(source, error) : resolved(undefined));
    \\          return all(actions);
    \\        }, true, error);
    \\      };
    \\      if (signal.aborted) { abortAlgorithm(); return done.promise; }
    \\      signal.addEventListener('abort', abortAlgorithm);
    \\    }
    \\    // Errors propagate forward, then backward; closing forward, then backward.
    \\    var onSourceError = function (e) { if (!preventAbort) shutdownWithAction(function () { return WritableStreamAbort(dest, e); }, true, e); else shutdown(true, e); };
    \\    var onDestError = function (e) { if (!preventCancel) shutdownWithAction(function () { return ReadableStreamCancel(source, e); }, true, e); else shutdown(true, e); };
    \\    var onSourceClose = function () { if (!preventClose) shutdownWithAction(function () { return WritableStreamDefaultWriterCloseWithErrorPropagation(writer); }, false); else shutdown(false); };
    \\    if (source.state === 'errored') onSourceError(source.storedError);
    \\    else upon(reader.closed.promise, function () { if (!shuttingDown) onSourceClose(); }, function (e) { if (!shuttingDown) onSourceError(e); });
    \\    if (dest.state === 'errored') onDestError(dest.storedError);
    \\    else upon(writer.closed.promise, undefined, function (e) { if (!shuttingDown) onDestError(e); });
    \\    if (source.state === 'closed') onSourceClose();
    \\    if (WritableStreamCloseQueuedOrInFlight(dest) || dest.state === 'closed') {
    \\      var destClosed = TE('the destination is closed');
    \\      if (!preventCancel) shutdownWithAction(function () { return ReadableStreamCancel(source, destClosed); }, true, destClosed);
    \\      else shutdown(true, destClosed);
    \\    }
    \\    var step = function () {
    \\      if (shuttingDown) return;
    \\      upon(writer.ready.promise, function () {
    \\        if (shuttingDown) return;
    \\        ReadableStreamDefaultReaderRead(reader, {
    \\          chunk: function (chunk) { currentWrite = handled(WritableStreamDefaultWriterWrite(writer, chunk)); step(); },
    \\          close: noop, error: noop
    \\        });
    \\      });
    \\    };
    \\    step();
    \\    return done.promise;
    \\  };
    \\
    \\  // §4.9.1 ReadableStreamTee.
    \\  var ReadableStreamDefaultTee = function (stream) {
    \\    var reader = AcquireReadableStreamDefaultReader(stream);
    \\    var reading = false, readAgain = false, canceled1 = false, canceled2 = false, reason1, reason2, branch1, branch2, cancelPromise = D();
    \\    var pull = function () {
    \\      if (reading) { readAgain = true; return resolved(undefined); }
    \\      reading = true;
    \\      ReadableStreamDefaultReaderRead(reader, {
    \\        chunk: function (chunk) {
    \\          micro(function () {
    \\            readAgain = false;
    \\            if (!canceled1) RSDCEnqueue(branch1.controller, chunk);
    \\            if (!canceled2) RSDCEnqueue(branch2.controller, chunk);
    \\            reading = false;
    \\            if (readAgain) pull();
    \\          });
    \\        },
    \\        close: function () {
    \\          reading = false;
    \\          if (!canceled1) RSDCClose(branch1.controller);
    \\          if (!canceled2) RSDCClose(branch2.controller);
    \\          if (!canceled1 || !canceled2) dRes(cancelPromise, undefined);
    \\        },
    \\        error: function () { reading = false; }
    \\      });
    \\      return resolved(undefined);
    \\    };
    \\    var cancel1 = function (reason) { canceled1 = true; reason1 = reason; if (canceled2) dRes(cancelPromise, ReadableStreamCancel(stream, [reason1, reason2])); return cancelPromise.promise; };
    \\    var cancel2 = function (reason) { canceled2 = true; reason2 = reason; if (canceled1) dRes(cancelPromise, ReadableStreamCancel(stream, [reason1, reason2])); return cancelPromise.promise; };
    \\    branch1 = CreateReadableStream(noop, pull, cancel1);
    \\    branch2 = CreateReadableStream(noop, pull, cancel2);
    \\    upon(reader.closed.promise, undefined, function (r) {
    \\      RSDCError(branch1.controller, r); RSDCError(branch2.controller, r);
    \\      if (!canceled1 || !canceled2) dRes(cancelPromise, undefined);
    \\    });
    \\    return [branch1.o, branch2.o];
    \\  };
    \\  var ReadableByteStreamTee = function (stream) {
    \\    var reader = AcquireReadableStreamDefaultReader(stream);
    \\    var reading = false, readAgain1 = false, readAgain2 = false, canceled1 = false, canceled2 = false, reason1, reason2, branch1, branch2, cancelPromise = D();
    \\    var forwardReaderError = function (thisReader) {
    \\      upon(thisReader.closed.promise, undefined, function (r) {
    \\        if (thisReader !== reader) return;
    \\        RBSCError(branch1.controller, r); RBSCError(branch2.controller, r);
    \\        if (!canceled1 || !canceled2) dRes(cancelPromise, undefined);
    \\      });
    \\    };
    \\    var cloneFailed = function (e) { RBSCError(branch1.controller, e); RBSCError(branch2.controller, e); dRes(cancelPromise, ReadableStreamCancel(stream, e)); };
    \\    var again = function () { reading = false; if (readAgain1) pull1(); else if (readAgain2) pull2(); };
    \\    var pullWithDefaultReader = function () {
    \\      if (reader.k === 'RSBR') { ReadableStreamBYOBReaderRelease(reader); reader = AcquireReadableStreamDefaultReader(stream); forwardReaderError(reader); }
    \\      ReadableStreamDefaultReaderRead(reader, {
    \\        chunk: function (chunk) {
    \\          micro(function () {
    \\            readAgain1 = false; readAgain2 = false;
    \\            var chunk2 = chunk;
    \\            if (!canceled1 && !canceled2) { try { chunk2 = cloneAsU8(chunk); } catch (e) { cloneFailed(e); return; } }
    \\            if (!canceled1) RBSCEnqueue(branch1.controller, chunk);
    \\            if (!canceled2) RBSCEnqueue(branch2.controller, chunk2);
    \\            again();
    \\          });
    \\        },
    \\        close: function () {
    \\          reading = false;
    \\          if (!canceled1) RBSCClose(branch1.controller);
    \\          if (!canceled2) RBSCClose(branch2.controller);
    \\          if (branch1.controller.pendingPullIntos.length > 0) RBSCRespond(branch1.controller, 0);
    \\          if (branch2.controller.pendingPullIntos.length > 0) RBSCRespond(branch2.controller, 0);
    \\          if (!canceled1 || !canceled2) dRes(cancelPromise, undefined);
    \\        },
    \\        error: function () { reading = false; }
    \\      });
    \\    };
    \\    var pullWithBYOBReader = function (view, forBranch2) {
    \\      if (reader.k === 'RSDR') { ReadableStreamDefaultReaderRelease(reader); reader = AcquireReadableStreamBYOBReader(stream); forwardReaderError(reader); }
    \\      var byobBranch = forBranch2 ? branch2 : branch1, otherBranch = forBranch2 ? branch1 : branch2;
    \\      ReadableStreamBYOBReaderRead(reader, view, 1, {
    \\        chunk: function (chunk) {
    \\          micro(function () {
    \\            readAgain1 = false; readAgain2 = false;
    \\            var byobCanceled = forBranch2 ? canceled2 : canceled1, otherCanceled = forBranch2 ? canceled1 : canceled2;
    \\            if (!otherCanceled) {
    \\              var cloned;
    \\              try { cloned = cloneAsU8(chunk); } catch (e) { cloneFailed(e); return; }
    \\              if (!byobCanceled) RBSCRespondWithNewView(byobBranch.controller, chunk);
    \\              RBSCEnqueue(otherBranch.controller, cloned);
    \\            } else if (!byobCanceled) RBSCRespondWithNewView(byobBranch.controller, chunk);
    \\            again();
    \\          });
    \\        },
    \\        close: function (chunk) {
    \\          reading = false;
    \\          var byobCanceled = forBranch2 ? canceled2 : canceled1, otherCanceled = forBranch2 ? canceled1 : canceled2;
    \\          if (!byobCanceled) RBSCClose(byobBranch.controller);
    \\          if (!otherCanceled) RBSCClose(otherBranch.controller);
    \\          if (chunk !== undefined) {
    \\            if (!byobCanceled) RBSCRespondWithNewView(byobBranch.controller, chunk);
    \\            if (!otherCanceled && otherBranch.controller.pendingPullIntos.length > 0) RBSCRespond(otherBranch.controller, 0);
    \\          }
    \\          if (!byobCanceled || !otherCanceled) dRes(cancelPromise, undefined);
    \\        },
    \\        error: function () { reading = false; }
    \\      });
    \\    };
    \\    var pull1 = function () {
    \\      if (reading) { readAgain1 = true; return resolved(undefined); }
    \\      reading = true;
    \\      var br = RBSCGetBYOBRequest(branch1.controller);
    \\      if (br === null) pullWithDefaultReader(); else pullWithBYOBReader(br.view, false);
    \\      return resolved(undefined);
    \\    };
    \\    var pull2 = function () {
    \\      if (reading) { readAgain2 = true; return resolved(undefined); }
    \\      reading = true;
    \\      var br = RBSCGetBYOBRequest(branch2.controller);
    \\      if (br === null) pullWithDefaultReader(); else pullWithBYOBReader(br.view, true);
    \\      return resolved(undefined);
    \\    };
    \\    var cancel1 = function (reason) { canceled1 = true; reason1 = reason; if (canceled2) dRes(cancelPromise, ReadableStreamCancel(stream, [reason1, reason2])); return cancelPromise.promise; };
    \\    var cancel2 = function (reason) { canceled2 = true; reason2 = reason; if (canceled1) dRes(cancelPromise, ReadableStreamCancel(stream, [reason1, reason2])); return cancelPromise.promise; };
    \\    branch1 = CreateReadableByteStream(noop, pull1, cancel1);
    \\    branch2 = CreateReadableByteStream(noop, pull2, cancel2);
    \\    forwardReaderError(reader);
    \\    return [branch1.o, branch2.o];
    \\  };
    \\
    \\  // §4.9.1 ReadableStreamFromIterable, over GetIterator(obj, async).
    \\  var getMethod = function (o, k) { var f = o[k]; if (f === undefined || f === null) return undefined; if (typeof f !== 'function') throw TE('not a function'); return f; };
    \\  var asyncFromSync = function (it, next) {
    \\    var wrap = function (r) { if (Object(r) !== r) throw TE('iterator result is not an object'); var d = !!r.done; return then(resolved(r.value), function (v) { return { value: v, done: d }; }); };
    \\    return {
    \\      next: function () { try { return wrap(next.call(it)); } catch (e) { return rejected(e); } },
    \\      'return': function (v) { try { var m = getMethod(it, 'return'); if (m === undefined) return resolved({ value: v, done: true }); return wrap(m.call(it, v)); } catch (e) { return rejected(e); } }
    \\    };
    \\  };
    \\  var ReadableStreamFromIterable = function (obj) {
    \\    var iterator, next;
    \\    var m = getMethod(obj, Symbol.asyncIterator);
    \\    if (m === undefined) {
    \\      var sm = getMethod(obj, Symbol.iterator);
    \\      if (sm === undefined) throw TE('the object is not iterable');
    \\      var si = sm.call(obj);
    \\      if (Object(si) !== si) throw TE('the iterator is not an object');
    \\      iterator = asyncFromSync(si, si.next); next = iterator.next;
    \\    } else {
    \\      iterator = m.call(obj);
    \\      if (Object(iterator) !== iterator) throw TE('the iterator is not an object');
    \\      next = iterator.next;
    \\    }
    \\    var s;
    \\    var pull = function () {
    \\      var r;
    \\      try { r = next.call(iterator); if (Object(r) !== r) throw TE('iterator result is not an object'); } catch (e) { return rejected(e); }
    \\      return then(resolved(r), function (res) {
    \\        if (Object(res) !== res) throw TE('iterator result is not an object');
    \\        if (res.done) RSDCClose(s.controller); else RSDCEnqueue(s.controller, res.value);
    \\      });
    \\    };
    \\    var cancel = function (reason) {
    \\      var ret, result;
    \\      try { ret = getMethod(iterator, 'return'); } catch (e) { return rejected(e); }
    \\      if (ret === undefined) return resolved(undefined);
    \\      try { result = ret.call(iterator, reason); } catch (e) { return rejected(e); }
    \\      return then(resolved(result), function (x) { if (Object(x) !== x) throw TE('iterator result is not an object'); });
    \\    };
    \\    s = CreateReadableStream(noop, pull, cancel, 0);
    \\    return s;
    \\  };
    \\
    \\  var pipeOptions = function (o) {
    \\    o = dict(o);
    \\    var r = { preventAbort: !!o.preventAbort, preventCancel: !!o.preventCancel, preventClose: !!o.preventClose, signal: o.signal };
    \\    if (r.signal !== undefined && (Object(r.signal) !== r.signal || !('aborted' in r.signal) || typeof r.signal.addEventListener !== 'function')) throw TE('signal is not an AbortSignal');
    \\    return r;
    \\  };
    \\
    \\  // §4.2 The ReadableStream class.
    \\  class ReadableStream {
    \\    constructor(underlyingSource, strategy) {
    \\      var src = underlyingSource === undefined ? null : underlyingSource;
    \\      if (src !== null && typeof src !== 'object' && typeof src !== 'function') throw TE('underlyingSource must be an object');
    \\      var st = toStrategy(strategy);
    \\      var d = dict(src);
    \\      var us = { autoAllocateChunkSize: d.autoAllocateChunkSize, cancel: callable(d.cancel, 'cancel'), pull: callable(d.pull, 'pull'), start: callable(d.start, 'start'), type: d.type };
    \\      if (us.autoAllocateChunkSize !== undefined) us.autoAllocateChunkSize = enforceRange(us.autoAllocateChunkSize);
    \\      if (us.type !== undefined) { us.type = String(us.type); if (us.type !== 'bytes') throw TE('invalid type'); }
    \\      var s = newStream(); R.set(this, s); s.o = this;
    \\      if (us.type === 'bytes') {
    \\        if (st.size !== undefined) throw RE('a byte stream\'s strategy has no size');
    \\        SetUpReadableByteStreamControllerFromUnderlyingSource(s, src, us, ExtractHighWaterMark(st, 0));
    \\      } else {
    \\        var size = ExtractSizeAlgorithm(st);
    \\        SetUpReadableStreamDefaultControllerFromUnderlyingSource(s, src, us, ExtractHighWaterMark(st, 1), size);
    \\      }
    \\    }
    \\    get locked() { return IsReadableStreamLocked(rec(this, 'RS')); }
    \\    cancel(reason) {
    \\      try { var s = rec(this, 'RS'); } catch (e) { return rejected(e); }
    \\      if (IsReadableStreamLocked(s)) return rejected(TE('the stream is locked'));
    \\      return ReadableStreamCancel(s, reason);
    \\    }
    \\    getReader(options) {
    \\      var s = rec(this, 'RS'), mode = dict(options).mode;
    \\      if (mode === undefined) return AcquireReadableStreamDefaultReader(s).o;
    \\      if (String(mode) !== 'byob') throw TE('invalid mode');
    \\      return AcquireReadableStreamBYOBReader(s).o;
    \\    }
    \\    pipeThrough(transform, options) {
    \\      var s = rec(this, 'RS');
    \\      var t = dict(transform), readable = t.readable, writable = t.writable;
    \\      var rr = rec(readable, 'RS'), wr = rec(writable, 'WS');
    \\      var o = pipeOptions(options);
    \\      if (IsReadableStreamLocked(s)) throw TE('the stream is locked');
    \\      if (IsWritableStreamLocked(wr)) throw TE('the writable stream is locked');
    \\      handled(ReadableStreamPipeTo(s, wr, o.preventClose, o.preventAbort, o.preventCancel, o.signal));
    \\      return rr.o;
    \\    }
    \\    pipeTo(destination, options) {
    \\      try {
    \\        var s = rec(this, 'RS');
    \\        if (!is(destination, 'WS')) throw TE('the destination is not a WritableStream');
    \\        var o = pipeOptions(options), w = R.get(destination);
    \\        if (IsReadableStreamLocked(s)) throw TE('the stream is locked');
    \\        if (IsWritableStreamLocked(w)) throw TE('the destination is locked');
    \\        return ReadableStreamPipeTo(s, w, o.preventClose, o.preventAbort, o.preventCancel, o.signal);
    \\      } catch (e) { return rejected(e); }
    \\    }
    \\    tee() {
    \\      var s = rec(this, 'RS');
    \\      return s.controller.k === 'RBSC' ? ReadableByteStreamTee(s) : ReadableStreamDefaultTee(s);
    \\    }
    \\    values(options) {
    \\      var s = rec(this, 'RS'), preventCancel = !!dict(options).preventCancel;
    \\      var it = { k: 'RSAI', reader: AcquireReadableStreamDefaultReader(s), preventCancel: preventCancel, ongoing: undefined, finished: false };
    \\      var o = Object.create(RSAsyncIteratorPrototype); R.set(o, it);
    \\      return o;
    \\    }
    \\    static from(asyncIterable) { return ReadableStreamFromIterable(asyncIterable).o; }
    \\  }
    \\  def(ReadableStream.prototype, Symbol.asyncIterator, ReadableStream.prototype.values);
    \\  tag(ReadableStream, 'ReadableStream');
    \\
    \\  // §4.2.5 Asynchronous iteration (WebIDL's async iterator, with the
    \\  // stream's "get the next iteration result" and "asynchronous iterator
    \\  // return" steps).
    \\  var RSAsyncIteratorPrototype = Object.create(AIP);
    \\  var END = {};
    \\  var iterNext = function (it) {
    \\    var reader = it.reader, d = D();
    \\    ReadableStreamDefaultReaderRead(reader, {
    \\      chunk: function (c) { dRes(d, c); },
    \\      close: function () { ReadableStreamDefaultReaderRelease(reader); dRes(d, END); },
    \\      error: function (e) { ReadableStreamDefaultReaderRelease(reader); dRej(d, e); }
    \\    });
    \\    return d.promise;
    \\  };
    \\  var iterReturn = function (it, arg) {
    \\    var reader = it.reader;
    \\    if (!it.preventCancel) { var result = ReadableStreamReaderGenericCancel(reader, arg); ReadableStreamDefaultReaderRelease(reader); return result; }
    \\    ReadableStreamDefaultReaderRelease(reader);
    \\    return resolved(undefined);
    \\  };
    \\  def(RSAsyncIteratorPrototype, 'next', function next() {
    \\    try { var it = rec(this, 'RSAI'); } catch (e) { return rejected(e); }
    \\    var steps = function () {
    \\      if (it.finished) return resolved({ value: undefined, done: true });
    \\      return then(iterNext(it), function (v) {
    \\        it.ongoing = undefined;
    \\        if (v === END) { it.finished = true; return { value: undefined, done: true }; }
    \\        return { value: v, done: false };
    \\      }, function (e) { it.ongoing = undefined; it.finished = true; throw e; });
    \\    };
    \\    it.ongoing = it.ongoing ? then(it.ongoing, steps, steps) : steps();
    \\    return it.ongoing;
    \\  });
    \\  def(RSAsyncIteratorPrototype, 'return', function (value) {
    \\    try { var it = rec(this, 'RSAI'); } catch (e) { return rejected(e); }
    \\    var steps = function () {
    \\      if (it.finished) return resolved({ value: value, done: true });
    \\      it.finished = true;
    \\      return iterReturn(it, value);
    \\    };
    \\    it.ongoing = it.ongoing ? then(it.ongoing, steps, steps) : steps();
    \\    return then(it.ongoing, function () { return { value: value, done: true }; });
    \\  });
    \\  Object.defineProperty(RSAsyncIteratorPrototype, Symbol.toStringTag, { value: 'ReadableStream AsyncIterator', configurable: true });
    \\
    \\  // §4.3 ReadableStreamDefaultReader, §4.5 ReadableStreamBYOBReader.
    \\  class ReadableStreamDefaultReader {
    \\    constructor(stream) { var r = { k: 'RSDR' }; var s = rec(stream, 'RS'); R.set(this, r); r.o = this; SetUpReadableStreamDefaultReader(r, s); }
    \\    get closed() { try { return rec(this, 'RSDR').closed.promise; } catch (e) { return rejected(e); } }
    \\    cancel(reason) {
    \\      try { var r = rec(this, 'RSDR'); } catch (e) { return rejected(e); }
    \\      if (r.stream === undefined) return rejected(TE('the reader is released'));
    \\      return ReadableStreamReaderGenericCancel(r, reason);
    \\    }
    \\    read() {
    \\      try { var r = rec(this, 'RSDR'); } catch (e) { return rejected(e); }
    \\      if (r.stream === undefined) return rejected(TE('the reader is released'));
    \\      var d = D();
    \\      ReadableStreamDefaultReaderRead(r, {
    \\        chunk: function (c) { dRes(d, { value: c, done: false }); },
    \\        close: function () { dRes(d, { value: undefined, done: true }); },
    \\        error: function (e) { dRej(d, e); }
    \\      });
    \\      return d.promise;
    \\    }
    \\    releaseLock() { var r = rec(this, 'RSDR'); if (r.stream !== undefined) ReadableStreamDefaultReaderRelease(r); }
    \\  }
    \\  tag(ReadableStreamDefaultReader, 'ReadableStreamDefaultReader');
    \\  class ReadableStreamBYOBReader {
    \\    constructor(stream) { var r = { k: 'RSBR' }; var s = rec(stream, 'RS'); R.set(this, r); r.o = this; SetUpReadableStreamBYOBReader(r, s); }
    \\    get closed() { try { return rec(this, 'RSBR').closed.promise; } catch (e) { return rejected(e); } }
    \\    cancel(reason) {
    \\      try { var r = rec(this, 'RSBR'); } catch (e) { return rejected(e); }
    \\      if (r.stream === undefined) return rejected(TE('the reader is released'));
    \\      return ReadableStreamReaderGenericCancel(r, reason);
    \\    }
    \\    read(view, options) {
    \\      var r, min;
    \\      try {
    \\        r = rec(this, 'RSBR');
    \\        if (!isView(view)) throw TE('read() needs an ArrayBufferView');
    \\        var o = dict(options);
    \\        min = o.min === undefined ? 1 : enforceRange(o.min);
    \\      } catch (e) { return rejected(e); }
    \\      if (view.byteLength === 0) return rejected(TE('the view is empty'));
    \\      if (view.buffer.byteLength === 0) return rejected(TE('the view\'s buffer is empty'));
    \\      if (detached(view.buffer)) return rejected(TE('the view\'s buffer is detached'));
    \\      if (min === 0) return rejected(TE('min must be greater than 0'));
    \\      if (taTag.call(view) !== undefined) { if (min > view.length) return rejected(RE('min is larger than the view')); }
    \\      else if (min > view.byteLength) return rejected(RE('min is larger than the view'));
    \\      if (r.stream === undefined) return rejected(TE('the reader is released'));
    \\      var d = D();
    \\      ReadableStreamBYOBReaderRead(r, view, min, {
    \\        chunk: function (c) { dRes(d, { value: c, done: false }); },
    \\        close: function (c) { dRes(d, { value: c, done: true }); },
    \\        error: function (e) { dRej(d, e); }
    \\      });
    \\      return d.promise;
    \\    }
    \\    releaseLock() { var r = rec(this, 'RSBR'); if (r.stream !== undefined) ReadableStreamBYOBReaderRelease(r); }
    \\  }
    \\  tag(ReadableStreamBYOBReader, 'ReadableStreamBYOBReader');
    \\
    \\  // §4.6 ReadableStreamDefaultController.
    \\  class ReadableStreamDefaultController {
    \\    constructor() { illegal(); }
    \\    get desiredSize() { return RSDCGetDesiredSize(rec(this, 'RSDC')); }
    \\    close() { var c = rec(this, 'RSDC'); if (!RSDCCanCloseOrEnqueue(c)) throw TE('the stream cannot be closed'); RSDCClose(c); }
    \\    enqueue(chunk) { var c = rec(this, 'RSDC'); if (!RSDCCanCloseOrEnqueue(c)) throw TE('the stream cannot be enqueued to'); RSDCEnqueue(c, chunk); }
    \\    error(e) { RSDCError(rec(this, 'RSDC'), e); }
    \\  }
    \\  tag(ReadableStreamDefaultController, 'ReadableStreamDefaultController');
    \\
    \\  // §4.7 ReadableByteStreamController, §4.8 ReadableStreamBYOBRequest.
    \\  class ReadableByteStreamController {
    \\    constructor() { illegal(); }
    \\    get byobRequest() { var br = RBSCGetBYOBRequest(rec(this, 'RBSC')); return br === null ? null : br.o; }
    \\    get desiredSize() { return RBSCGetDesiredSize(rec(this, 'RBSC')); }
    \\    close() {
    \\      var c = rec(this, 'RBSC');
    \\      if (c.closeRequested) throw TE('the stream is already closing');
    \\      if (c.stream.state !== 'readable') throw TE('the stream is not readable');
    \\      RBSCClose(c);
    \\    }
    \\    enqueue(chunk) {
    \\      var c = rec(this, 'RBSC');
    \\      if (!isView(chunk)) throw TE('enqueue() needs an ArrayBufferView');
    \\      if (chunk.byteLength === 0) throw TE('the chunk is empty');
    \\      if (chunk.buffer.byteLength === 0) throw TE('the chunk\'s buffer is empty');
    \\      if (c.closeRequested) throw TE('the stream is closing');
    \\      if (c.stream.state !== 'readable') throw TE('the stream is not readable');
    \\      RBSCEnqueue(c, chunk);
    \\    }
    \\    error(e) { RBSCError(rec(this, 'RBSC'), e); }
    \\  }
    \\  tag(ReadableByteStreamController, 'ReadableByteStreamController');
    \\  class ReadableStreamBYOBRequest {
    \\    constructor() { illegal(); }
    \\    get view() { return rec(this, 'BYOBReq').view; }
    \\    respond(bytesWritten) {
    \\      var br = rec(this, 'BYOBReq'), n = enforceRange(bytesWritten);
    \\      if (br.controller === undefined) throw TE('the request is no longer valid');
    \\      if (detached(br.view.buffer)) throw TE('the view\'s buffer is detached');
    \\      RBSCRespond(br.controller, n);
    \\    }
    \\    respondWithNewView(view) {
    \\      var br = rec(this, 'BYOBReq');
    \\      if (!isView(view)) throw TE('respondWithNewView() needs an ArrayBufferView');
    \\      if (br.controller === undefined) throw TE('the request is no longer valid');
    \\      if (detached(view.buffer)) throw TE('the view\'s buffer is detached');
    \\      RBSCRespondWithNewView(br.controller, view);
    \\    }
    \\  }
    \\  tag(ReadableStreamBYOBRequest, 'ReadableStreamBYOBRequest');
    \\
    \\  // ---------------------------------------------------------------- §5 WritableStream
    \\  var InitializeWritableStream = function (s) {
    \\    s.state = 'writable'; s.storedError = undefined; s.writer = undefined; s.controller = undefined;
    \\    s.inFlightWriteRequest = undefined; s.closeRequest = undefined; s.inFlightCloseRequest = undefined;
    \\    s.pendingAbortRequest = undefined; s.writeRequests = Q(); s.backpressure = false;
    \\    return s;
    \\  };
    \\  var IsWritableStreamLocked = function (s) { return s.writer !== undefined; };
    \\  var AcquireWritableStreamDefaultWriter = function (s) { var w = { k: 'WSDW' }; mk(WritableStreamDefaultWriter, w); SetUpWritableStreamDefaultWriter(w, s); return w; };
    \\  var CreateWritableStream = function (start, write, close, abort, hwm, size) {
    \\    var s = InitializeWritableStream({ k: 'WS' }); mk(WritableStream, s);
    \\    var c = { k: 'WSDC' }; mk(WritableStreamDefaultController, c);
    \\    SetUpWritableStreamDefaultController(s, c, start, write, close, abort, hwm, size);
    \\    return s;
    \\  };
    \\  // §5.5.2 Interfacing with controllers.
    \\  var WritableStreamAbort = function (s, reason) {
    \\    if (s.state === 'closed' || s.state === 'errored') return resolved(undefined);
    \\    var ac = s.controller.abortController;
    \\    if (ac !== undefined) ac.abort(reason);
    \\    var state = s.state;
    \\    if (state === 'closed' || state === 'errored') return resolved(undefined);
    \\    if (s.pendingAbortRequest !== undefined) return s.pendingAbortRequest.promise.promise;
    \\    var wasAlreadyErroring = false;
    \\    if (state === 'erroring') { wasAlreadyErroring = true; reason = undefined; }
    \\    var d = D();
    \\    s.pendingAbortRequest = { promise: d, reason: reason, wasAlreadyErroring: wasAlreadyErroring };
    \\    if (!wasAlreadyErroring) WritableStreamStartErroring(s, reason);
    \\    return d.promise;
    \\  };
    \\  var WritableStreamClose = function (s) {
    \\    var state = s.state;
    \\    if (state === 'closed' || state === 'errored') return rejected(TE('the stream is closed or errored'));
    \\    var d = D();
    \\    s.closeRequest = d;
    \\    var w = s.writer;
    \\    if (w !== undefined && s.backpressure && state === 'writable') dRes(w.ready, undefined);
    \\    WSDCClose(s.controller);
    \\    return d.promise;
    \\  };
    \\  var WritableStreamAddWriteRequest = function (s) { var d = D(); qPush(s.writeRequests, d); return d.promise; };
    \\  var WritableStreamCloseQueuedOrInFlight = function (s) { return s.closeRequest !== undefined || s.inFlightCloseRequest !== undefined; };
    \\  var WritableStreamDealWithRejection = function (s, error) {
    \\    if (s.state === 'writable') { WritableStreamStartErroring(s, error); return; }
    \\    WritableStreamFinishErroring(s);
    \\  };
    \\  var WritableStreamFinishErroring = function (s) {
    \\    s.state = 'errored';
    \\    s.controller.errorSteps();
    \\    var storedError = s.storedError;
    \\    var reqs = qDrain(s.writeRequests); s.writeRequests = Q();
    \\    for (var i = 0; i < reqs.length; i++) dRej(reqs[i], storedError);
    \\    if (s.pendingAbortRequest === undefined) { WritableStreamRejectCloseAndClosedPromiseIfNeeded(s); return; }
    \\    var ar = s.pendingAbortRequest; s.pendingAbortRequest = undefined;
    \\    if (ar.wasAlreadyErroring) { dRej(ar.promise, storedError); WritableStreamRejectCloseAndClosedPromiseIfNeeded(s); return; }
    \\    upon(s.controller.abortSteps(ar.reason), function () { dRes(ar.promise, undefined); WritableStreamRejectCloseAndClosedPromiseIfNeeded(s); }, function (r) { dRej(ar.promise, r); WritableStreamRejectCloseAndClosedPromiseIfNeeded(s); });
    \\  };
    \\  var WritableStreamFinishInFlightClose = function (s) {
    \\    dRes(s.inFlightCloseRequest, undefined); s.inFlightCloseRequest = undefined;
    \\    if (s.state === 'erroring') {
    \\      s.storedError = undefined;
    \\      if (s.pendingAbortRequest !== undefined) { dRes(s.pendingAbortRequest.promise, undefined); s.pendingAbortRequest = undefined; }
    \\    }
    \\    s.state = 'closed';
    \\    if (s.writer !== undefined) dRes(s.writer.closed, undefined);
    \\  };
    \\  var WritableStreamFinishInFlightCloseWithError = function (s, error) {
    \\    dRej(s.inFlightCloseRequest, error); s.inFlightCloseRequest = undefined;
    \\    if (s.pendingAbortRequest !== undefined) { dRej(s.pendingAbortRequest.promise, error); s.pendingAbortRequest = undefined; }
    \\    WritableStreamDealWithRejection(s, error);
    \\  };
    \\  var WritableStreamFinishInFlightWrite = function (s) { dRes(s.inFlightWriteRequest, undefined); s.inFlightWriteRequest = undefined; };
    \\  var WritableStreamFinishInFlightWriteWithError = function (s, error) { dRej(s.inFlightWriteRequest, error); s.inFlightWriteRequest = undefined; WritableStreamDealWithRejection(s, error); };
    \\  var WritableStreamHasOperationMarkedInFlight = function (s) { return s.inFlightWriteRequest !== undefined || s.inFlightCloseRequest !== undefined; };
    \\  var WritableStreamMarkCloseRequestInFlight = function (s) { s.inFlightCloseRequest = s.closeRequest; s.closeRequest = undefined; };
    \\  var WritableStreamMarkFirstWriteRequestInFlight = function (s) { s.inFlightWriteRequest = qShift(s.writeRequests); };
    \\  var WritableStreamRejectCloseAndClosedPromiseIfNeeded = function (s) {
    \\    if (s.closeRequest !== undefined) { dRej(s.closeRequest, s.storedError); s.closeRequest = undefined; }
    \\    var w = s.writer;
    \\    if (w !== undefined) { dRej(w.closed, s.storedError); handled(w.closed.promise); }
    \\  };
    \\  var WritableStreamStartErroring = function (s, reason) {
    \\    var c = s.controller;
    \\    s.state = 'erroring'; s.storedError = reason;
    \\    if (s.writer !== undefined) WritableStreamDefaultWriterEnsureReadyPromiseRejected(s.writer, reason);
    \\    if (!WritableStreamHasOperationMarkedInFlight(s) && c.started) WritableStreamFinishErroring(s);
    \\  };
    \\  var WritableStreamUpdateBackpressure = function (s, bp) {
    \\    var w = s.writer;
    \\    if (w !== undefined && bp !== s.backpressure) { if (bp) w.ready = D(); else dRes(w.ready, undefined); }
    \\    s.backpressure = bp;
    \\  };
    \\  // §5.5.3 Writers.
    \\  var SetUpWritableStreamDefaultWriter = function (w, s) {
    \\    if (IsWritableStreamLocked(s)) throw TE('the stream is locked');
    \\    w.stream = s; s.writer = w;
    \\    var state = s.state;
    \\    if (state === 'writable') {
    \\      w.ready = !WritableStreamCloseQueuedOrInFlight(s) && s.backpressure ? D() : dResolved(undefined);
    \\      w.closed = D();
    \\    } else if (state === 'erroring') { w.ready = dRejected(s.storedError); w.closed = D(); }
    \\    else if (state === 'closed') { w.ready = dResolved(undefined); w.closed = dResolved(undefined); }
    \\    else { w.ready = dRejected(s.storedError); w.closed = dRejected(s.storedError); }
    \\  };
    \\  var WritableStreamDefaultWriterCloseWithErrorPropagation = function (w) {
    \\    var s = w.stream, state = s.state;
    \\    if (WritableStreamCloseQueuedOrInFlight(s) || state === 'closed') return resolved(undefined);
    \\    if (state === 'errored') return rejected(s.storedError);
    \\    return WritableStreamClose(s);
    \\  };
    \\  var WritableStreamDefaultWriterEnsureClosedPromiseRejected = function (w, e) { if (w.closed.pending) dRej(w.closed, e); else w.closed = dRejected(e); handled(w.closed.promise); };
    \\  var WritableStreamDefaultWriterEnsureReadyPromiseRejected = function (w, e) { if (w.ready.pending) dRej(w.ready, e); else w.ready = dRejected(e); handled(w.ready.promise); };
    \\  var WritableStreamDefaultWriterGetDesiredSize = function (w) {
    \\    var s = w.stream, state = s.state;
    \\    if (state === 'errored' || state === 'erroring') return null;
    \\    if (state === 'closed') return 0;
    \\    return WSDCGetDesiredSize(s.controller);
    \\  };
    \\  var WritableStreamDefaultWriterRelease = function (w) {
    \\    var e = TE('the writer was released');
    \\    WritableStreamDefaultWriterEnsureReadyPromiseRejected(w, e);
    \\    WritableStreamDefaultWriterEnsureClosedPromiseRejected(w, e);
    \\    w.stream.writer = undefined; w.stream = undefined;
    \\  };
    \\  var WritableStreamDefaultWriterWrite = function (w, chunk) {
    \\    var s = w.stream, c = s.controller;
    \\    var size = WSDCGetChunkSize(c, chunk);
    \\    if (s !== w.stream) return rejected(TE('the writer was released'));
    \\    var state = s.state;
    \\    if (state === 'errored') return rejected(s.storedError);
    \\    if (WritableStreamCloseQueuedOrInFlight(s) || state === 'closed') return rejected(TE('the stream is closing or closed'));
    \\    if (state === 'erroring') return rejected(s.storedError);
    \\    var p = WritableStreamAddWriteRequest(s);
    \\    WSDCWrite(c, chunk, size);
    \\    return p;
    \\  };
    \\  // §5.5.4 Default controllers.
    \\  var closeSentinel = {};
    \\  var SetUpWritableStreamDefaultController = function (s, c, start, write, close, abort, hwm, size) {
    \\    c.stream = s; s.controller = c; ResetQueue(c);
    \\    c.abortController = typeof g.AbortController === 'function' ? new g.AbortController() : undefined;
    \\    c.started = false; c.strategySizeAlgorithm = size; c.strategyHWM = hwm;
    \\    c.writeAlgorithm = write; c.closeAlgorithm = close; c.abortAlgorithm = abort;
    \\    c.abortSteps = WSDCAbortSteps; c.errorSteps = WSDCErrorSteps;
    \\    WritableStreamUpdateBackpressure(s, WSDCGetBackpressure(c));
    \\    var startResult = start();
    \\    upon(resolved(startResult), function () { c.started = true; WSDCAdvanceQueueIfNeeded(c); }, function (r) { c.started = true; WritableStreamDealWithRejection(s, r); });
    \\  };
    \\  var WSDCAbortSteps = function (reason) { var result = this.abortAlgorithm(reason); WSDCClearAlgorithms(this); return result; };
    \\  var WSDCErrorSteps = function () { ResetQueue(this); };
    \\  var WSDCAdvanceQueueIfNeeded = function (c) {
    \\    var s = c.stream;
    \\    if (!c.started || s.inFlightWriteRequest !== undefined) return;
    \\    if (s.state === 'erroring') { WritableStreamFinishErroring(s); return; }
    \\    if (qLen(c.queue) === 0) return;
    \\    var value = PeekQueueValue(c);
    \\    if (value === closeSentinel) WSDCProcessClose(c); else WSDCProcessWrite(c, value);
    \\  };
    \\  var WSDCClearAlgorithms = function (c) { c.writeAlgorithm = undefined; c.closeAlgorithm = undefined; c.abortAlgorithm = undefined; c.strategySizeAlgorithm = undefined; };
    \\  var WSDCClose = function (c) { EnqueueValueWithSize(c, closeSentinel, 0); WSDCAdvanceQueueIfNeeded(c); };
    \\  var WSDCError = function (c, e) { WSDCClearAlgorithms(c); WritableStreamStartErroring(c.stream, e); };
    \\  var WSDCErrorIfNeeded = function (c, e) { if (c.stream.state === 'writable') WSDCError(c, e); };
    \\  var WSDCGetBackpressure = function (c) { return WSDCGetDesiredSize(c) <= 0; };
    \\  var WSDCGetChunkSize = function (c, chunk) {
    \\    if (c.strategySizeAlgorithm === undefined) return 1;
    \\    try { return c.strategySizeAlgorithm(chunk); } catch (e) { WSDCErrorIfNeeded(c, e); return 1; }
    \\  };
    \\  var WSDCGetDesiredSize = function (c) { return c.strategyHWM - c.queueTotalSize; };
    \\  var WSDCProcessClose = function (c) {
    \\    var s = c.stream;
    \\    WritableStreamMarkCloseRequestInFlight(s);
    \\    DequeueValue(c);
    \\    var p = c.closeAlgorithm();
    \\    WSDCClearAlgorithms(c);
    \\    upon(p, function () { WritableStreamFinishInFlightClose(s); }, function (r) { WritableStreamFinishInFlightCloseWithError(s, r); });
    \\  };
    \\  var WSDCProcessWrite = function (c, chunk) {
    \\    var s = c.stream;
    \\    WritableStreamMarkFirstWriteRequestInFlight(s);
    \\    upon(c.writeAlgorithm(chunk), function () {
    \\      WritableStreamFinishInFlightWrite(s);
    \\      DequeueValue(c);
    \\      if (!WritableStreamCloseQueuedOrInFlight(s) && s.state === 'writable') WritableStreamUpdateBackpressure(s, WSDCGetBackpressure(c));
    \\      WSDCAdvanceQueueIfNeeded(c);
    \\    }, function (r) {
    \\      if (s.state === 'writable') WSDCClearAlgorithms(c);
    \\      WritableStreamFinishInFlightWriteWithError(s, r);
    \\    });
    \\  };
    \\  var WSDCWrite = function (c, chunk, size) {
    \\    try { EnqueueValueWithSize(c, chunk, size); } catch (e) { WSDCErrorIfNeeded(c, e); return; }
    \\    var s = c.stream;
    \\    if (!WritableStreamCloseQueuedOrInFlight(s) && s.state === 'writable') WritableStreamUpdateBackpressure(s, WSDCGetBackpressure(c));
    \\    WSDCAdvanceQueueIfNeeded(c);
    \\  };
    \\
    \\  // §5.2 The WritableStream class.
    \\  class WritableStream {
    \\    constructor(underlyingSink, strategy) {
    \\      var sink = underlyingSink === undefined ? null : underlyingSink;
    \\      if (sink !== null && typeof sink !== 'object' && typeof sink !== 'function') throw TE('underlyingSink must be an object');
    \\      var st = toStrategy(strategy);
    \\      var d = dict(sink);
    \\      var us = { abort: callable(d.abort, 'abort'), close: callable(d.close, 'close'), start: callable(d.start, 'start'), type: d.type, write: callable(d.write, 'write') };
    \\      if (us.type !== undefined) throw RE('invalid type');
    \\      var s = InitializeWritableStream({ k: 'WS' }); R.set(this, s); s.o = this;
    \\      var size = ExtractSizeAlgorithm(st), hwm = ExtractHighWaterMark(st, 1);
    \\      var c = { k: 'WSDC' }; mk(WritableStreamDefaultController, c);
    \\      var start = us.start ? function () { return us.start.call(sink, c.o); } : noop;
    \\      var write = us.write ? function (chunk) { return promiseCall(us.write, sink, [chunk, c.o]); } : function () { return resolved(undefined); };
    \\      var close = us.close ? function () { return promiseCall(us.close, sink, []); } : function () { return resolved(undefined); };
    \\      var abort = us.abort ? function (r) { return promiseCall(us.abort, sink, [r]); } : function () { return resolved(undefined); };
    \\      SetUpWritableStreamDefaultController(s, c, start, write, close, abort, hwm, size);
    \\    }
    \\    get locked() { return IsWritableStreamLocked(rec(this, 'WS')); }
    \\    abort(reason) {
    \\      try { var s = rec(this, 'WS'); } catch (e) { return rejected(e); }
    \\      if (IsWritableStreamLocked(s)) return rejected(TE('the stream is locked'));
    \\      return WritableStreamAbort(s, reason);
    \\    }
    \\    close() {
    \\      try { var s = rec(this, 'WS'); } catch (e) { return rejected(e); }
    \\      if (IsWritableStreamLocked(s)) return rejected(TE('the stream is locked'));
    \\      if (WritableStreamCloseQueuedOrInFlight(s)) return rejected(TE('the stream is already closing'));
    \\      return WritableStreamClose(s);
    \\    }
    \\    getWriter() { return AcquireWritableStreamDefaultWriter(rec(this, 'WS')).o; }
    \\  }
    \\  tag(WritableStream, 'WritableStream');
    \\
    \\  // §5.3 WritableStreamDefaultWriter.
    \\  class WritableStreamDefaultWriter {
    \\    constructor(stream) { var w = { k: 'WSDW' }; var s = rec(stream, 'WS'); R.set(this, w); w.o = this; SetUpWritableStreamDefaultWriter(w, s); }
    \\    get closed() { try { return rec(this, 'WSDW').closed.promise; } catch (e) { return rejected(e); } }
    \\    get desiredSize() { var w = rec(this, 'WSDW'); if (w.stream === undefined) throw TE('the writer is released'); return WritableStreamDefaultWriterGetDesiredSize(w); }
    \\    get ready() { try { return rec(this, 'WSDW').ready.promise; } catch (e) { return rejected(e); } }
    \\    abort(reason) {
    \\      try { var w = rec(this, 'WSDW'); } catch (e) { return rejected(e); }
    \\      if (w.stream === undefined) return rejected(TE('the writer is released'));
    \\      return WritableStreamAbort(w.stream, reason);
    \\    }
    \\    close() {
    \\      try { var w = rec(this, 'WSDW'); } catch (e) { return rejected(e); }
    \\      var s = w.stream;
    \\      if (s === undefined) return rejected(TE('the writer is released'));
    \\      if (WritableStreamCloseQueuedOrInFlight(s)) return rejected(TE('the stream is already closing'));
    \\      return WritableStreamClose(s);
    \\    }
    \\    releaseLock() { var w = rec(this, 'WSDW'); if (w.stream !== undefined) WritableStreamDefaultWriterRelease(w); }
    \\    write(chunk) {
    \\      try { var w = rec(this, 'WSDW'); } catch (e) { return rejected(e); }
    \\      if (w.stream === undefined) return rejected(TE('the writer is released'));
    \\      return WritableStreamDefaultWriterWrite(w, chunk);
    \\    }
    \\  }
    \\  tag(WritableStreamDefaultWriter, 'WritableStreamDefaultWriter');
    \\
    \\  // §5.4 WritableStreamDefaultController.
    \\  class WritableStreamDefaultController {
    \\    constructor() { illegal(); }
    \\    error(e) { var c = rec(this, 'WSDC'); if (c.stream.state === 'writable') WSDCError(c, e); }
    \\  }
    \\  if (typeof g.AbortController === 'function') Object.defineProperty(WritableStreamDefaultController.prototype, 'signal', { configurable: true, get: function () { return rec(this, 'WSDC').abortController.signal; } });
    \\  tag(WritableStreamDefaultController, 'WritableStreamDefaultController');
    \\
    \\  // ---------------------------------------------------------------- §6 TransformStream
    \\  var InitializeTransformStream = function (t, startPromise, wHWM, wSize, rHWM, rSize) {
    \\    var start = function () { return startPromise; };
    \\    t.writable = CreateWritableStream(start, function (chunk) { return TransformStreamDefaultSinkWriteAlgorithm(t, chunk); }, function () { return TransformStreamDefaultSinkCloseAlgorithm(t); }, function (r) { return TransformStreamDefaultSinkAbortAlgorithm(t, r); }, wHWM, wSize);
    \\    t.readable = CreateReadableStream(start, function () { return TransformStreamDefaultSourcePullAlgorithm(t); }, function (r) { return TransformStreamDefaultSourceCancelAlgorithm(t, r); }, rHWM, rSize);
    \\    t.backpressure = undefined; t.backpressureChangePromise = undefined;
    \\    TransformStreamSetBackpressure(t, true);
    \\    t.controller = undefined;
    \\  };
    \\  var TransformStreamError = function (t, e) { RSDCError(t.readable.controller, e); TransformStreamErrorWritableAndUnblockWrite(t, e); };
    \\  var TransformStreamErrorWritableAndUnblockWrite = function (t, e) { TSDCClearAlgorithms(t.controller); WSDCErrorIfNeeded(t.writable.controller, e); TransformStreamUnblockWrite(t); };
    \\  var TransformStreamUnblockWrite = function (t) { if (t.backpressure) TransformStreamSetBackpressure(t, false); };
    \\  var TransformStreamSetBackpressure = function (t, bp) {
    \\    if (t.backpressureChangePromise !== undefined) dRes(t.backpressureChangePromise, undefined);
    \\    t.backpressureChangePromise = D(); t.backpressure = bp;
    \\  };
    \\  var TSDCClearAlgorithms = function (c) { c.transformAlgorithm = undefined; c.flushAlgorithm = undefined; c.cancelAlgorithm = undefined; };
    \\  var TSDCEnqueue = function (c, chunk) {
    \\    var t = c.stream, rc = t.readable.controller;
    \\    if (!RSDCCanCloseOrEnqueue(rc)) throw TE('the readable side cannot be enqueued to');
    \\    try { RSDCEnqueue(rc, chunk); } catch (e) { TransformStreamErrorWritableAndUnblockWrite(t, e); throw t.readable.storedError; }
    \\    var bp = RSDCHasBackpressure(rc);
    \\    if (bp !== t.backpressure) TransformStreamSetBackpressure(t, true);
    \\  };
    \\  var TSDCError = function (c, e) { TransformStreamError(c.stream, e); };
    \\  var TSDCPerformTransform = function (c, chunk) {
    \\    return then(c.transformAlgorithm(chunk), undefined, function (r) { TransformStreamError(c.stream, r); throw r; });
    \\  };
    \\  var TSDCTerminate = function (c) { var t = c.stream; RSDCClose(t.readable.controller); TransformStreamErrorWritableAndUnblockWrite(t, TE('the transform stream was terminated')); };
    \\  var TransformStreamDefaultSinkWriteAlgorithm = function (t, chunk) {
    \\    var c = t.controller;
    \\    if (t.backpressure) {
    \\      return then(t.backpressureChangePromise.promise, function () {
    \\        var w = t.writable;
    \\        if (w.state === 'erroring') throw w.storedError;
    \\        return TSDCPerformTransform(c, chunk);
    \\      });
    \\    }
    \\    return TSDCPerformTransform(c, chunk);
    \\  };
    \\  var TransformStreamDefaultSinkAbortAlgorithm = function (t, reason) {
    \\    var c = t.controller;
    \\    if (c.finishPromise !== undefined) return c.finishPromise.promise;
    \\    var readable = t.readable, fp = c.finishPromise = D();
    \\    var p = c.cancelAlgorithm(reason);
    \\    TSDCClearAlgorithms(c);
    \\    upon(p, function () {
    \\      if (readable.state === 'errored') dRej(fp, readable.storedError);
    \\      else { RSDCError(readable.controller, reason); dRes(fp, undefined); }
    \\    }, function (r) { RSDCError(readable.controller, r); dRej(fp, r); });
    \\    return fp.promise;
    \\  };
    \\  var TransformStreamDefaultSinkCloseAlgorithm = function (t) {
    \\    var c = t.controller;
    \\    if (c.finishPromise !== undefined) return c.finishPromise.promise;
    \\    var readable = t.readable, fp = c.finishPromise = D();
    \\    var p = c.flushAlgorithm();
    \\    TSDCClearAlgorithms(c);
    \\    upon(p, function () {
    \\      if (readable.state === 'errored') dRej(fp, readable.storedError);
    \\      else { RSDCClose(readable.controller); dRes(fp, undefined); }
    \\    }, function (r) { RSDCError(readable.controller, r); dRej(fp, r); });
    \\    return fp.promise;
    \\  };
    \\  var TransformStreamDefaultSourceCancelAlgorithm = function (t, reason) {
    \\    var c = t.controller;
    \\    if (c.finishPromise !== undefined) return c.finishPromise.promise;
    \\    var writable = t.writable, fp = c.finishPromise = D();
    \\    var p = c.cancelAlgorithm(reason);
    \\    TSDCClearAlgorithms(c);
    \\    upon(p, function () {
    \\      if (writable.state === 'errored') dRej(fp, writable.storedError);
    \\      else { WSDCErrorIfNeeded(writable.controller, reason); TransformStreamUnblockWrite(t); dRes(fp, undefined); }
    \\    }, function (r) { WSDCErrorIfNeeded(writable.controller, r); TransformStreamUnblockWrite(t); dRej(fp, r); });
    \\    return fp.promise;
    \\  };
    \\  var TransformStreamDefaultSourcePullAlgorithm = function (t) {
    \\    TransformStreamSetBackpressure(t, false);
    \\    return t.backpressureChangePromise.promise;
    \\  };
    \\
    \\  // §6.2 The TransformStream class.
    \\  class TransformStream {
    \\    constructor(transformer, writableStrategy, readableStrategy) {
    \\      var tr = transformer === undefined ? null : transformer;
    \\      if (tr !== null && typeof tr !== 'object' && typeof tr !== 'function') throw TE('transformer must be an object');
    \\      var ws = toStrategy(writableStrategy), rs = toStrategy(readableStrategy);
    \\      var d = dict(tr);
    \\      var td = { cancel: callable(d.cancel, 'cancel'), flush: callable(d.flush, 'flush'), readableType: d.readableType, start: callable(d.start, 'start'), transform: callable(d.transform, 'transform'), writableType: d.writableType };
    \\      if (td.readableType !== undefined) throw RE('invalid readableType');
    \\      if (td.writableType !== undefined) throw RE('invalid writableType');
    \\      var rHWM = ExtractHighWaterMark(rs, 0), rSize = ExtractSizeAlgorithm(rs);
    \\      var wHWM = ExtractHighWaterMark(ws, 1), wSize = ExtractSizeAlgorithm(ws);
    \\      var t = { k: 'TS' }; R.set(this, t); t.o = this;
    \\      var startPromise = D();
    \\      InitializeTransformStream(t, startPromise.promise, wHWM, wSize, rHWM, rSize);
    \\      var c = { k: 'TSDC' }; mk(TransformStreamDefaultController, c);
    \\      SetUpTransformStreamDefaultControllerFromTransformer(t, c, tr, td);
    \\      if (td.start) dRes(startPromise, td.start.call(tr, c.o)); else dRes(startPromise, undefined);
    \\    }
    \\    get readable() { return rec(this, 'TS').readable.o; }
    \\    get writable() { return rec(this, 'TS').writable.o; }
    \\  }
    \\  tag(TransformStream, 'TransformStream');
    \\  var SetUpTransformStreamDefaultController = function (t, c, transform, flush, cancel) {
    \\    c.stream = t; t.controller = c;
    \\    c.transformAlgorithm = transform; c.flushAlgorithm = flush; c.cancelAlgorithm = cancel; c.finishPromise = undefined;
    \\  };
    \\  var SetUpTransformStreamDefaultControllerFromTransformer = function (t, c, tr, td) {
    \\    var transform = td.transform ? function (chunk) { return promiseCall(td.transform, tr, [chunk, c.o]); } : function (chunk) { try { TSDCEnqueue(c, chunk); return resolved(undefined); } catch (e) { return rejected(e); } };
    \\    var flush = td.flush ? function () { return promiseCall(td.flush, tr, [c.o]); } : function () { return resolved(undefined); };
    \\    var cancel = td.cancel ? function (r) { return promiseCall(td.cancel, tr, [r]); } : function () { return resolved(undefined); };
    \\    SetUpTransformStreamDefaultController(t, c, transform, flush, cancel);
    \\  };
    \\  // §6.3 TransformStreamDefaultController.
    \\  class TransformStreamDefaultController {
    \\    constructor() { illegal(); }
    \\    get desiredSize() { return RSDCGetDesiredSize(rec(this, 'TSDC').stream.readable.controller); }
    \\    enqueue(chunk) { TSDCEnqueue(rec(this, 'TSDC'), chunk); }
    \\    error(reason) { TSDCError(rec(this, 'TSDC'), reason); }
    \\    terminate() { TSDCTerminate(rec(this, 'TSDC')); }
    \\  }
    \\  tag(TransformStreamDefaultController, 'TransformStreamDefaultController');
    \\  // A transform stream the platform makes from functions (the Encoding and
    \\  // Compression standards' "set up" of a TransformStream).
    \\  var makeTransform = function (self, transform, flush) {
    \\    var t = { k: 'TS' };
    \\    InitializeTransformStream(t, resolved(undefined), 1, function () { return 1; }, 0, function () { return 1; });
    \\    var c = { k: 'TSDC' }; mk(TransformStreamDefaultController, c);
    \\    SetUpTransformStreamDefaultController(t, c, function (chunk) { try { transform(chunk, c); return resolved(undefined); } catch (e) { return rejected(e); } },
    \\      function () { try { if (flush) flush(c); return resolved(undefined); } catch (e) { return rejected(e); } }, function () { return resolved(undefined); });
    \\    return t;
    \\  };
    \\
    \\  // ---------------------------------------------------------------- §7 Queuing strategies
    \\  var byteLengthSize = ({ size(chunk) { return chunk.byteLength; } }).size;
    \\  var countSize = ({ size() { return 1; } }).size;
    \\  var strategyInit = function (init) {
    \\    if (Object(init) !== init) throw TE('the strategy needs an init dictionary');
    \\    if (init.highWaterMark === undefined) throw TE('highWaterMark is required');
    \\    return Number(init.highWaterMark);
    \\  };
    \\  class ByteLengthQueuingStrategy {
    \\    constructor(init) { var r = { k: 'BLQS', highWaterMark: strategyInit(init) }; R.set(this, r); }
    \\    get highWaterMark() { return rec(this, 'BLQS').highWaterMark; }
    \\    get size() { rec(this, 'BLQS'); return byteLengthSize; }
    \\  }
    \\  tag(ByteLengthQueuingStrategy, 'ByteLengthQueuingStrategy');
    \\  class CountQueuingStrategy {
    \\    constructor(init) { var r = { k: 'CQS', highWaterMark: strategyInit(init) }; R.set(this, r); }
    \\    get highWaterMark() { return rec(this, 'CQS').highWaterMark; }
    \\    get size() { rec(this, 'CQS'); return countSize; }
    \\  }
    \\  tag(CountQueuingStrategy, 'CountQueuingStrategy');
    \\
    \\  // ---------------------------------------------------------------- Encoding Standard §5
    \\  var bufferSource = function (chunk) {
    \\    if (chunk instanceof ArrayBuffer) return new Uint8Array(chunk);
    \\    if (isView(chunk)) return new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength);
    \\    throw TE('the chunk is not an ArrayBuffer or ArrayBufferView');
    \\  };
    \\  var concat = function (parts, n) { var out = new Uint8Array(n), off = 0; for (var i = 0; i < parts.length; i++) { out.set(parts[i], off); off += parts[i].length; } return out; };
    \\  class TextEncoderStream {
    \\    constructor() {
    \\      var enc = new g.TextEncoder(), pendingHigh = null;
    \\      var t = makeTransform(this, function (chunk, c) {
    \\        var s = String(chunk);
    \\        if (pendingHigh !== null) { s = pendingHigh + s; pendingHigh = null; }
    \\        var last = s.length ? s.charCodeAt(s.length - 1) : 0;
    \\        if (last >= 0xd800 && last < 0xdc00) { pendingHigh = s.charAt(s.length - 1); s = s.slice(0, -1); }
    \\        if (s.length) TSDCEnqueue(c, enc.encode(s));
    \\      }, function (c) { if (pendingHigh !== null) TSDCEnqueue(c, new Uint8Array([0xef, 0xbf, 0xbd])); });
    \\      t.k = 'TES'; R.set(this, t);
    \\    }
    \\    get encoding() { rec(this, 'TES'); return 'utf-8'; }
    \\    get readable() { return rec(this, 'TES').readable.o; }
    \\    get writable() { return rec(this, 'TES').writable.o; }
    \\  }
    \\  tag(TextEncoderStream, 'TextEncoderStream');
    \\  // Whether the realm's TextDecoder honours {stream: true}: asked once. When
    \\  // it does not, the stream holds a UTF-8 sequence split across chunks
    \\  // itself, and strips the BOM itself (a later chunk's EF BB BF is text).
    \\  var decoderStreams;
    \\  var decoderStreamsCheck = function () {
    \\    if (decoderStreams === undefined) {
    \\      try { var d = new g.TextDecoder('utf-8'); decoderStreams = d.decode(new Uint8Array([0xe2, 0x82]), { stream: true }) === '' && d.decode(new Uint8Array([0xac])) === '€'; } catch (e) { decoderStreams = false; }
    \\    }
    \\    return decoderStreams;
    \\  };
    \\  var utf8Incomplete = function (b) {
    \\    var n = b.length;
    \\    for (var i = n - 1; i >= 0 && i >= n - 4; i--) {
    \\      var x = b[i];
    \\      if ((x & 0xc0) === 0x80) continue;
    \\      var need = x >= 0xf0 ? 4 : x >= 0xe0 ? 3 : x >= 0xc0 ? 2 : 1;
    \\      return i + need > n ? i : n;
    \\    }
    \\    return n;
    \\  };
    \\  class TextDecoderStream {
    \\    constructor(label, options) {
    \\      label = label === undefined ? 'utf-8' : String(label);
    \\      var o = dict(options), fatal = !!o.fatal, ignoreBOM = !!o.ignoreBOM;
    \\      var dec = new g.TextDecoder(label, { fatal: fatal, ignoreBOM: ignoreBOM });
    \\      var r = { k: 'TDS', encoding: dec.encoding, fatal: fatal, ignoreBOM: ignoreBOM };
    \\      var t;
    \\      if (decoderStreamsCheck()) {
    \\        t = makeTransform(this, function (chunk, c) { var s = dec.decode(bufferSource(chunk), { stream: true }); if (s !== '') TSDCEnqueue(c, s); },
    \\          function (c) { var s = dec.decode(); if (s !== '') TSDCEnqueue(c, s); });
    \\      } else {
    \\        var own = new g.TextDecoder(label, { fatal: fatal, ignoreBOM: true }), utf8 = /^utf-?8$|^unicode-1-1-utf-8$/i.test(dec.encoding), held = null, started = false;
    \\        t = makeTransform(this, function (chunk, c) {
    \\          var b = bufferSource(chunk);
    \\          if (held !== null) { var m = new Uint8Array(held.length + b.length); m.set(held); m.set(b, held.length); b = m; held = null; }
    \\          var cut = utf8 ? utf8Incomplete(b) : b.length;
    \\          if (cut < b.length) { held = b.slice(cut); b = b.subarray(0, cut); }
    \\          if (!b.length) return;
    \\          if (!started) { started = true; if (!ignoreBOM && b.length >= 3 && b[0] === 0xef && b[1] === 0xbb && b[2] === 0xbf) b = b.subarray(3); }
    \\          var s = own.decode(b);
    \\          if (s !== '') TSDCEnqueue(c, s);
    \\        }, function (c) {
    \\          if (held !== null) { if (fatal) throw TE('The encoded data was not valid.'); TSDCEnqueue(c, '�'); }
    \\        });
    \\      }
    \\      t.k = 'TDS'; t.encoding = r.encoding; t.fatal = fatal; t.ignoreBOM = ignoreBOM; R.set(this, t);
    \\    }
    \\    get encoding() { return rec(this, 'TDS').encoding; }
    \\    get fatal() { return rec(this, 'TDS').fatal; }
    \\    get ignoreBOM() { return rec(this, 'TDS').ignoreBOM; }
    \\    get readable() { return rec(this, 'TDS').readable.o; }
    \\    get writable() { return rec(this, 'TDS').writable.o; }
    \\  }
    \\  tag(TextDecoderStream, 'TextDecoderStream');
    \\
    \\  // ---------------------------------------------------------------- Compression Standard
    \\  // Not incremental: the natives take and give a whole buffer, so the chunks
    \\  // are gathered and the result is enqueued at flush.
    \\  var formats = { gzip: 1, deflate: 1, 'deflate-raw': 1 };
    \\  var compressionClass = function (name, k, native) {
    \\    var C = class {
    \\      constructor(format) {
    \\        format = String(format);
    \\        if (!formats[format]) throw TE('Unsupported compression format: \'' + format + '\'');
    \\        var parts = [], n = 0;
    \\        var t = makeTransform(this, function (chunk) { var b = bufferSource(chunk); parts.push(b.slice()); n += b.length; },
    \\          function (c) { var out = native(concat(parts, n), format); parts = []; if (out.length) TSDCEnqueue(c, out); });
    \\        t.k = k; R.set(this, t);
    \\      }
    \\      get readable() { return rec(this, k).readable.o; }
    \\      get writable() { return rec(this, k).writable.o; }
    \\    };
    \\    Object.defineProperty(C, 'name', { value: name, configurable: true });
    \\    tag(C, name);
    \\    return C;
    \\  };
    \\
    \\  var install = function (name, v) { Object.defineProperty(g, name, { value: v, writable: true, configurable: true, enumerable: false }); };
    \\  install('ReadableStream', ReadableStream);
    \\  install('ReadableStreamDefaultReader', ReadableStreamDefaultReader);
    \\  install('ReadableStreamDefaultController', ReadableStreamDefaultController);
    \\  install('ReadableStreamBYOBReader', ReadableStreamBYOBReader);
    \\  install('ReadableByteStreamController', ReadableByteStreamController);
    \\  install('ReadableStreamBYOBRequest', ReadableStreamBYOBRequest);
    \\  install('WritableStream', WritableStream);
    \\  install('WritableStreamDefaultWriter', WritableStreamDefaultWriter);
    \\  install('WritableStreamDefaultController', WritableStreamDefaultController);
    \\  install('TransformStream', TransformStream);
    \\  install('TransformStreamDefaultController', TransformStreamDefaultController);
    \\  install('ByteLengthQueuingStrategy', ByteLengthQueuingStrategy);
    \\  install('CountQueuingStrategy', CountQueuingStrategy);
    \\  install('TextEncoderStream', TextEncoderStream);
    \\  install('TextDecoderStream', TextDecoderStream);
    \\  if (typeof g.__deflate === 'function') { var deflate = g.__deflate; install('CompressionStream', compressionClass('CompressionStream', 'CS', function (b, f) { return deflate(b, f); })); }
    \\  if (typeof g.__inflate === 'function') { var inflate = g.__inflate; install('DecompressionStream', compressionClass('DecompressionStream', 'DS', function (b, f) { return inflate(b, f); })); }
    \\
    \\  // The platform's helpers (Fetch's body: "fully read", "is disturbed").
    \\  return {
    \\    fromBytes: function (u8) {
    \\      var copy = new Uint8Array(u8);
    \\      var s = CreateReadableByteStream(noop, function () { return resolved(undefined); }, function () { return resolved(undefined); });
    \\      if (copy.length) RBSCEnqueue(s.controller, copy);
    \\      RBSCClose(s.controller);
    \\      return s.o;
    \\    },
    \\    // A byte stream the network feeds as a response's body arrives
    \\    // (Fetch §4.6's "process response body", chunk by chunk).
    \\    fromSource: function () {
    \\      var s = CreateReadableByteStream(noop, function () { return resolved(undefined); }, function () { return resolved(undefined); });
    \\      var open = true;
    \\      return {
    \\        stream: s.o,
    \\        enqueue: function (u8) { if (open && u8.length) try { RBSCEnqueue(s.controller, u8); } catch (e) { open = false; } },
    \\        close: function () { if (open) { open = false; try { RBSCClose(s.controller); } catch (e) {} } },
    \\        error: function (e) { if (open) { open = false; try { RBSCError(s.controller, e); } catch (x) {} } }
    \\      };
    \\    },
    \\    readAll: function (stream) {
    \\      try {
    \\        var s = rec(stream, 'RS');
    \\        if (IsReadableStreamLocked(s)) throw TE('the body stream is locked');
    \\      } catch (e) { return rejected(e); }
    \\      var reader = AcquireReadableStreamDefaultReader(s), parts = [], n = 0, d = D(), enc;
    \\      var step = function () {
    \\        ReadableStreamDefaultReaderRead(reader, {
    \\          chunk: function (c) {
    \\            var b;
    \\            if (c instanceof Uint8Array) b = c.slice();
    \\            else if (c instanceof ArrayBuffer) b = new Uint8Array(c.slice(0));
    \\            else if (isView(c)) b = new Uint8Array(c.buffer.slice(c.byteOffset, c.byteOffset + c.byteLength));
    \\            else if (typeof c === 'string') { enc = enc || new g.TextEncoder(); b = enc.encode(c); }
    \\            else {
    \\              var e = TE('the body stream yielded a chunk that is not bytes');
    \\              handled(ReadableStreamReaderGenericCancel(reader, e)); ReadableStreamDefaultReaderRelease(reader); dRej(d, e); return;
    \\            }
    \\            parts.push(b); n += b.length;
    \\            micro(step);
    \\          },
    \\          close: function () { ReadableStreamDefaultReaderRelease(reader); dRes(d, concat(parts, n)); },
    \\          error: function (e) { ReadableStreamDefaultReaderRelease(reader); dRej(d, e); }
    \\        });
    \\      };
    \\      step();
    \\      return d.promise;
    \\    },
    \\    isDisturbed: function (stream) { return is(stream, 'RS') && R.get(stream).disturbed; },
    \\    isLocked: function (stream) { return is(stream, 'RS') && IsReadableStreamLocked(R.get(stream)); }
    \\  };
    \\})
;

// The tests: a bare engine, the stand-ins below, the source installed on
// its global as `H`'s helpers, then a case that logs to `out`; the jobs
// run to the end and `out` is compared whole.

fn eval(vm: *Vm, src: []const u8) !Value {
    const code = js.compiler.compile(std.testing.allocator, &vm.heap, &vm.strings, src, .{}) catch |e| {
        std.debug.print("compile failed: {s} (at {d})\n", .{ js.compiler.last_error, js.compiler.last_error_at });
        return e;
    };
    return js.interp.runScript(vm, code, vm.global.asValue(), null, null, Value.undefined_) catch |e| {
        if (e == error.Exception) {
            const s = vm.toString(vm.exception) catch unreachable;
            const u = try vm.utf8(s, std.testing.allocator);
            defer std.testing.allocator.free(u);
            std.debug.print("threw: {s}\n", .{u});
        }
        return e;
    };
}

fn expectRun(case: []const u8, want: []const u8, stress: bool) !void {
    const a = std.testing.allocator;
    const region = try a.alloc(u8, 32 << 20);
    defer a.free(region);
    const vm = try a.create(Vm);
    defer a.destroy(vm);
    try vm.init(region, a);
    defer vm.deinit();
    _ = try eval(vm, test_prelude);
    _ = try eval(vm, "var H = " ++ source ++ "(globalThis);");
    vm.heap.stress = stress;
    _ = try eval(vm, case);
    try vm.runJobs();
    vm.heap.stress = false;
    // Every rejection a case leaves is one it handles: none come from
    // the streams' own promises.
    var stray: usize = 0;
    while (vm.takeUnhandled()) |reason| : (stray += 1) {
        const ru = try vm.utf8(try vm.toString(reason), a);
        defer a.free(ru);
        std.debug.print("unhandled rejection: {s}\n", .{ru});
    }
    const u = try vm.utf8(try vm.toString(try eval(vm, "out")), a);
    defer a.free(u);
    var got: []const u8 = u;
    while (got.len > 0 and got[got.len - 1] == '\n') got = got[0 .. got.len - 1];
    try std.testing.expectEqualStrings(want, got);
    try std.testing.expectEqual(@as(usize, 0), stray);
    if (stress) try std.testing.expect(vm.heap.collections > 100);
}

test "streams: the source is one balanced script" {
    var depth: i32 = 0;
    for (source) |c| {
        if (c == '{') depth += 1;
        if (c == '}') depth -= 1;
    }
    try std.testing.expectEqual(@as(i32, 0), depth);
}

/// The tests' stand-ins for what the page provides (a TextDecoder without
/// `stream`, like the page's; an AbortController; compression natives
/// that reverse the bytes) and the log the cases write to.
const test_prelude =
    \\if (typeof TextEncoder === 'undefined') {
    \\  globalThis.TextEncoder = function TextEncoder() { this.encoding = 'utf-8'; };
    \\  TextEncoder.prototype.encode = function (s) {
    \\    s = String(s === undefined ? '' : s); var out = [];
    \\    for (var i = 0; i < s.length; i++) {
    \\      var c = s.codePointAt(i); if (c > 0xffff) i++;
    \\      if (c < 0x80) out.push(c);
    \\      else if (c < 0x800) out.push(0xc0 | (c >> 6), 0x80 | (c & 63));
    \\      else if (c < 0x10000) out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
    \\      else out.push(0xf0 | (c >> 18), 0x80 | ((c >> 12) & 63), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
    \\    }
    \\    return new Uint8Array(out);
    \\  };
    \\  // Like the page's: no {stream: true}.
    \\  globalThis.TextDecoder = function TextDecoder(label, o) { this.encoding = (label || 'utf-8').toLowerCase(); this.fatal = !!(o && o.fatal); this.ignoreBOM = !!(o && o.ignoreBOM); };
    \\  TextDecoder.prototype.decode = function (buf) {
    \\    if (buf === undefined) return '';
    \\    var b = buf instanceof ArrayBuffer ? new Uint8Array(buf) : new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
    \\    var out = '', i = 0;
    \\    if (!this.ignoreBOM && b.length >= 3 && b[0] === 0xef && b[1] === 0xbb && b[2] === 0xbf) i = 3;
    \\    while (i < b.length) {
    \\      var c = b[i++];
    \\      if (c < 0x80) out += String.fromCharCode(c);
    \\      else if (c < 0xe0) out += String.fromCharCode(((c & 31) << 6) | (b[i++] & 63));
    \\      else if (c < 0xf0) out += String.fromCharCode(((c & 15) << 12) | ((b[i++] & 63) << 6) | (b[i++] & 63));
    \\      else out += String.fromCodePoint(((c & 7) << 18) | ((b[i++] & 63) << 12) | ((b[i++] & 63) << 6) | (b[i++] & 63));
    \\    }
    \\    return out;
    \\  };
    \\}
    \\if (typeof AbortController === 'undefined') {
    \\  globalThis.AbortSignal = function AbortSignal() { this.aborted = false; this.reason = undefined; this.l = []; };
    \\  AbortSignal.prototype.addEventListener = function (t, f) { this.l.push(f); };
    \\  AbortSignal.prototype.removeEventListener = function (t, f) { this.l = this.l.filter(function (x) { return x !== f; }); };
    \\  globalThis.AbortController = function AbortController() { this.signal = new AbortSignal(); };
    \\  AbortController.prototype.abort = function (r) { var s = this.signal; if (s.aborted) return; s.aborted = true; s.reason = r === undefined ? new Error('AbortError') : r; s.l.slice().forEach(function (f) { f.call(s, { type: 'abort' }); }); };
    \\}
    \\// Stand-ins for the page's compression natives: they reverse the bytes, and
    \\// refuse input that starts with 0.
    \\globalThis.__deflate = function (u8, f) { return u8.slice().reverse(); };
    \\globalThis.__inflate = function (u8, f) { if (u8[0] === 0) throw new TypeError('corrupt ' + f); return u8.slice().reverse(); };
    \\var out = '';
    \\var log = function () { out += Array.prototype.map.call(arguments, String).join(' ') + '\n'; };
    \\var T = function (f) { f().then(undefined, function (e) { log('EXC', e, e && e.stack); }); };
    \\var tick = async function (n) { for (var i = 0; i < n; i++) await null; };
    \\var setTimeout0 = function (f) { Promise.resolve().then(f); };
    \\var esc = function (s) { return String(s).replace(/[^\x20-\x7e]/g, function (c) { return '<' + c.charCodeAt(0).toString(16) + '>'; }); };
    \\var show = function (r) { return r.done ? 'done' : String(r.value); };
;

test "streams: a default reader reads, closes, errors and cancels in the spec's order" {
    try expectRun(
        \\T(async function () {
        \\  var c, rs = new ReadableStream({ start(x) { c = x; } });
        \\  var r = rs.getReader();
        \\  r.read().then(function (v) { log('r1', show(v)); });
        \\  r.read().then(function (v) { log('r2', show(v)); });
        \\  r.read().then(function (v) { log('r3', show(v)); });
        \\  r.closed.then(function () { log('closed'); });
        \\  c.enqueue('a'); c.enqueue('b'); c.close();
        \\  try { c.enqueue('x'); } catch (e) { log('enqueue after close:', e.name); }
        \\  try { c.close(); } catch (e) { log('close twice:', e.name); }
        \\  log('sync end', c.desiredSize);
        \\  await r.closed;
        \\  log('after close', show(await r.read()));
        \\  // An error rejects the pending reads and closed, with the same reason.
        \\  var c2, r2 = new ReadableStream({ start(x) { c2 = x; } }).getReader();
        \\  var pe = r2.read();
        \\  var boom = new Error('boom');
        \\  c2.error(boom);
        \\  try { await pe; } catch (e) { log('read rejects', e === boom); }
        \\  try { await r2.closed; } catch (e) { log('closed rejects', e === boom); }
        \\  log('errored desiredSize', c2.desiredSize);
        \\  // Cancel: the queue is dropped, pending reads end, the source's cancel runs.
        \\  var rs3 = new ReadableStream({ start(x) { x.enqueue(1); x.enqueue(2); }, cancel(reason) { log('source cancel', reason); return Promise.resolve('ignored'); } }, { highWaterMark: 5 });
        \\  var r3 = rs3.getReader();
        \\  log('first', show(await r3.read()));
        \\  var cr = await r3.cancel('why');
        \\  log('cancel resolves', cr);
        \\  log('read after cancel', show(await r3.read()));
        \\  // releaseLock rejects a pending read with a TypeError, and closed too.
        \\  var r4 = new ReadableStream().getReader();
        \\  var p4 = r4.read();
        \\  r4.releaseLock();
        \\  try { await p4; } catch (e) { log('pending read on release:', e.name); }
        \\  try { await r4.closed; } catch (e) { log('closed on release:', e.name); }
        \\  try { await r4.read(); } catch (e) { log('read when released:', e.name); }
        \\  // A locked stream cannot be read by another or cancelled.
        \\  var rs5 = new ReadableStream(); rs5.getReader();
        \\  try { rs5.getReader(); } catch (e) { log('second reader:', e.name); }
        \\  try { await rs5.cancel(); } catch (e) { log('cancel locked:', e.name); }
        \\  // A throwing start errors the constructor; a rejecting one errors the stream.
        \\  try { new ReadableStream({ start() { throw new Error('s'); } }); } catch (e) { log('start throws:', e.message); }
        \\  var rs6 = new ReadableStream({ start() { return Promise.reject(new Error('later')); } });
        \\  try { await rs6.getReader().read(); } catch (e) { log('start rejects:', e.message); }
        \\});
    ,
        \\enqueue after close: TypeError
        \\close twice: TypeError
        \\sync end 0
        \\r1 a
        \\r2 b
        \\closed
        \\r3 done
        \\after close done
        \\read rejects true
        \\closed rejects true
        \\errored desiredSize null
        \\first 1
        \\source cancel why
        \\cancel resolves undefined
        \\read after cancel done
        \\pending read on release: TypeError
        \\closed on release: TypeError
        \\read when released: TypeError
        \\second reader: TypeError
        \\cancel locked: TypeError
        \\start throws: s
        \\start rejects: later
    , false);
}

test "streams: pull runs after start, while desiredSize is positive, never re-entrantly; size and highWaterMark set backpressure" {
    try expectRun(
        \\T(async function () {
        \\  var c, pulls = 0, release;
        \\  var rs = new ReadableStream({
        \\    start(x) { c = x; log('start ds', x.desiredSize); return new Promise(function (res) { release = res; }); },
        \\    pull(x) { pulls++; log('pull', pulls, 'ds', x.desiredSize); if (pulls <= 2) x.enqueue('p' + pulls); return new Promise(function (res) { setTimeout0(res); }); }
        \\  }, { highWaterMark: 2 });
        \\  log('before start resolves, pulls', pulls);
        \\  release();
        \\  await tick(10);
        \\  log('after start, pulls', pulls, 'ds', c.desiredSize);
        \\  var r = rs.getReader();
        \\  log('read', show(await r.read()));
        \\  await tick(10);
        \\  log('pulls', pulls, 'ds', c.desiredSize);
        \\  // A size function and highWaterMark: desiredSize is hwm - total size.
        \\  var c2;
        \\  var rs2 = new ReadableStream({ start(x) { c2 = x; } }, { highWaterMark: 10, size(ch) { return ch.length; } });
        \\  c2.enqueue('abcd'); log('ds after 4', c2.desiredSize);
        \\  c2.enqueue('abcdefgh'); log('ds after 12', c2.desiredSize);
        \\  try { c2.enqueue({ length: -1 }); } catch (e) { log('negative size:', e.name); }
        \\  log('stream errored by bad size', String(c2.desiredSize));
        \\  // CountQueuingStrategy and ByteLengthQueuingStrategy.
        \\  var cq = new CountQueuingStrategy({ highWaterMark: 3 }), bq = new ByteLengthQueuingStrategy({ highWaterMark: 16 });
        \\  log('strategies', cq.highWaterMark, cq.size(), bq.highWaterMark, bq.size(new Uint8Array(5)), bq.size.name, bq.size === new ByteLengthQueuingStrategy({ highWaterMark: 1 }).size);
        \\  var c3; new ReadableStream({ start(x) { c3 = x; } }, bq); c3.enqueue(new Uint8Array(10)); log('byte length ds', c3.desiredSize);
        \\  try { new CountQueuingStrategy({}); } catch (e) { log('no hwm:', e.name); }
        \\  try { new ReadableStream({}, { highWaterMark: -1 }); } catch (e) { log('negative hwm:', e.name); }
        \\  try { new ReadableStream({}, { size: 5 }); } catch (e) { log('size not callable:', e.name); }
        \\  // A pull that throws errors the stream.
        \\  var rs4 = new ReadableStream({ pull() { throw new Error('pull failed'); } });
        \\  try { await rs4.getReader().read(); } catch (e) { log('pull throws:', e.message); }
        \\});
    ,
        \\start ds 2
        \\before start resolves, pulls 0
        \\pull 1 ds 2
        \\pull 2 ds 1
        \\after start, pulls 2 ds 0
        \\pull 3 ds 1
        \\read p1
        \\pulls 3 ds 1
        \\ds after 4 6
        \\ds after 12 -2
        \\negative size: RangeError
        \\stream errored by bad size null
        \\strategies 3 1 16 5 size true
        \\byte length ds 6
        \\no hwm: TypeError
        \\negative hwm: RangeError
        \\size not callable: TypeError
        \\pull throws: pull failed
    , false);
}

test "streams: a writable stream's ready, desiredSize, close and abort keep their order, and a sink's error errors it" {
    try expectRun(
        \\T(async function () {
        \\  var resolvers = [];
        \\  var ws = new WritableStream({
        \\    start() { log('start'); },
        \\    write(c) { log('sink write', c); return new Promise(function (res) { resolvers.push(res); }); },
        \\    close() { log('sink close'); }
        \\  }, { highWaterMark: 2 });
        \\  var w = ws.getWriter();
        \\  var ready0 = w.ready;
        \\  log('ds', w.desiredSize);
        \\  w.write('a').then(function () { log('write a done'); });
        \\  w.write('b').then(function () { log('write b done'); });
        \\  log('ds after two', w.desiredSize);
        \\  w.write('c');
        \\  log('ds after three', w.desiredSize, 'ready replaced', ready0 !== w.ready);
        \\  w.ready.then(function () { log('ready'); });
        \\  await tick(3);
        \\  resolvers.shift()();
        \\  await tick(3);
        \\  resolvers.shift()();
        \\  await tick(3);
        \\  w.close().then(function () { log('close done'); });
        \\  w.closed.then(function () { log('closed'); });
        \\  try { await w.write('d'); } catch (e) { log('write after close:', e.name); }
        \\  resolvers.shift()();
        \\  await w.closed;
        \\  log('ds closed', w.desiredSize);
        \\  // Abort while a write is in flight: the sink's abort waits for it.
        \\  var res2;
        \\  var ws2 = new WritableStream({
        \\    write(c) { log('w2 write', c); return new Promise(function (r) { res2 = r; }); },
        \\    abort(r) { log('w2 sink abort', r); }
        \\  });
        \\  var w2 = ws2.getWriter();
        \\  await tick(2);
        \\  w2.write(1).then(function () { log('w2 write 1 resolved'); });
        \\  w2.write(2).catch(function (e) { log('w2 write 2 rejected', e); });
        \\  await tick(2);
        \\  var ap = w2.abort('reason');
        \\  log('w2 ds while erroring', String(w2.desiredSize));
        \\  w2.ready.catch(function (e) { log('w2 ready rejected', e); });
        \\  w2.closed.catch(function (e) { log('w2 closed rejected', e); });
        \\  ap.then(function () { log('w2 abort resolved'); });
        \\  await tick(3);
        \\  log('w2 releasing the write');
        \\  res2();
        \\  await ap;
        \\  await tick(3);
        \\  // A sink write that rejects errors the stream; later writes reject.
        \\  var ws3 = new WritableStream({ write(c) { if (c === 2) return Promise.reject(new Error('disk full')); } });
        \\  var w3 = ws3.getWriter();
        \\  await w3.write(1);
        \\  try { await w3.write(2); } catch (e) { log('w3 write rejects', e.message); }
        \\  try { await w3.write(3); } catch (e) { log('w3 later write rejects', e.message); }
        \\  try { await w3.closed; } catch (e) { log('w3 closed rejects', e.message); }
        \\  // controller.error, and the controller's signal on abort.
        \\  var ctl;
        \\  var ws4 = new WritableStream({ start(c) { ctl = c; } });
        \\  log('signal aborted before', ctl.signal.aborted);
        \\  ws4.abort('gone');
        \\  log('signal aborted after', ctl.signal.aborted, ctl.signal.reason);
        \\  var ws5 = new WritableStream({ start(c) { c.error(new Error('ctl error')); } });
        \\  try { await ws5.getWriter().write(1); } catch (e) { log('w5', e.message); }
        \\  // releaseLock rejects closed and ready with TypeErrors; the stream is usable again.
        \\  var ws6 = new WritableStream(); var w6 = ws6.getWriter(); w6.releaseLock();
        \\  try { await w6.closed; } catch (e) { log('released closed:', e.name); }
        \\  log('locked', ws6.locked);
        \\  try { await w6.write(1); } catch (e) { log('released write:', e.name); }
        \\  try { w6.desiredSize; } catch (e) { log('released desiredSize:', e.name); }
        \\  await ws6.close(); log('ws6 closed');
        \\});
    ,
        \\start
        \\ds 2
        \\ds after two 0
        \\ds after three -1 ready replaced true
        \\sink write a
        \\sink write b
        \\write a done
        \\sink write c
        \\write b done
        \\ready
        \\write after close: TypeError
        \\sink close
        \\close done
        \\closed
        \\ds closed 0
        \\w2 write 1
        \\w2 ds while erroring null
        \\w2 ready rejected reason
        \\w2 releasing the write
        \\w2 sink abort reason
        \\w2 write 1 resolved
        \\w2 write 2 rejected reason
        \\w2 abort resolved
        \\w2 closed rejected reason
        \\w3 write rejects disk full
        \\w3 later write rejects disk full
        \\w3 closed rejects disk full
        \\signal aborted before false
        \\signal aborted after true gone
        \\w5 ctl error
        \\released closed: TypeError
        \\locked false
        \\released write: TypeError
        \\released desiredSize: TypeError
        \\ws6 closed
    , false);
}

test "streams: pipeTo closes, aborts and cancels as its options say, and stops on a signal" {
    try expectRun(
        \\var sink = function (name, extra) {
        \\  var got = [];
        \\  var ws = new WritableStream(Object.assign({
        \\    write(c) { got.push(c); },
        \\    close() { log(name, 'sink close', got.join()); },
        \\    abort(r) { log(name, 'sink abort', r); }
        \\  }, extra || {}));
        \\  return ws;
        \\};
        \\var source = function (name, chunks, end) {
        \\  return new ReadableStream({
        \\    start(c) { chunks.forEach(function (x) { c.enqueue(x); }); if (end === 'close') c.close(); else if (end) c.error(end); },
        \\    cancel(r) { log(name, 'source cancel', r); }
        \\  });
        \\};
        \\T(async function () {
        \\  await source('a', [1, 2, 3], 'close').pipeTo(sink('a'));
        \\  log('a resolved');
        \\  var ws = sink('b');
        \\  await source('b', [1, 2], 'close').pipeTo(ws, { preventClose: true });
        \\  log('b resolved, dest locked', ws.locked);
        \\  var w = ws.getWriter(); await w.write(9); await w.close();
        \\  try { await source('c', [1], 'src-err').pipeTo(sink('c')); } catch (e) { log('c rejects', e); }
        \\  var wsd = sink('d');
        \\  try { await source('d', [1], 'src-err').pipeTo(wsd, { preventAbort: true }); } catch (e) { log('d rejects', e); }
        \\  log('d dest still writable', wsd.getWriter().desiredSize);
        \\  // The destination errors: the source is cancelled unless preventCancel.
        \\  var bad = function () { return new WritableStream({ write() { throw 'sink-err'; } }); };
        \\  try { await new ReadableStream({ pull(c) { c.enqueue('x'); }, cancel(r) { log('e source cancel', r); } }).pipeTo(bad()); } catch (e) { log('e rejects', e); }
        \\  var rsf = new ReadableStream({ pull(c) { c.enqueue('x'); }, cancel(r) { log('never'); } });
        \\  try { await rsf.pipeTo(bad(), { preventCancel: true }); } catch (e) { log('f rejects', e, 'source locked', rsf.locked); }
        \\  // A closed destination cancels the source with a TypeError.
        \\  var closed = new WritableStream(); await closed.close();
        \\  try { await source('g', [1], null).pipeTo(closed); } catch (e) { log('g rejects', e.name); }
        \\  // A signal aborts the pipe: the destination aborted, the source cancelled.
        \\  var ac = new AbortController();
        \\  var p = new ReadableStream({ pull(c) { return tick(2).then(function () { c.enqueue('y'); }); }, cancel(r) { log('h source cancel', r); } }).pipeTo(sink('h'), { signal: ac.signal });
        \\  await tick(5);
        \\  ac.abort('stop');
        \\  try { await p; } catch (e) { log('h rejects', e); }
        \\  var ac2 = new AbortController(); ac2.abort('early');
        \\  try { await source('i', [1], null).pipeTo(sink('i'), { signal: ac2.signal, preventAbort: true }); } catch (e) { log('i rejects', e); }
        \\  // Locked ends are refused.
        \\  var lr = source('j', [], null); lr.getReader();
        \\  try { await lr.pipeTo(sink('j')); } catch (e) { log('locked source:', e.name); }
        \\  try { await source('k', [], null).pipeTo({}); } catch (e) { log('not a writable:', e.name); }
        \\  // Backpressure: a slow sink with highWaterMark 1 has at most a few chunks pulled ahead.
        \\  var pulled = 0, written = [], ahead = 0;
        \\  var slow = new WritableStream({ write(c) { written.push(c); return tick(6); } }, { highWaterMark: 1 });
        \\  var n = 0;
        \\  await new ReadableStream({ pull(c) { pulled++; ahead = Math.max(ahead, pulled - written.length); if (n < 5) c.enqueue(n++); else c.close(); } }, { highWaterMark: 0 }).pipeTo(slow);
        \\  log('slow sink got', written.join(), 'pulls', pulled, 'most pulled ahead of the sink', ahead);
        \\});
    ,
        \\a sink close 1,2,3
        \\a resolved
        \\b resolved, dest locked false
        \\b sink close 1,2,9
        \\c sink abort src-err
        \\c rejects src-err
        \\d rejects src-err
        \\d dest still writable 1
        \\e source cancel sink-err
        \\e rejects sink-err
        \\f rejects sink-err source locked false
        \\g source cancel TypeError: the destination is closed
        \\g rejects TypeError
        \\h source cancel stop
        \\h sink abort stop
        \\h rejects stop
        \\i source cancel early
        \\i rejects early
        \\locked source: TypeError
        \\not a writable: TypeError
        \\slow sink got 0,1,2,3,4 pulls 6 most pulled ahead of the sink 1
    , false);
}

test "streams: a transform stream holds writes under backpressure, flushes, terminates, and carries errors both ways" {
    try expectRun(
        \\T(async function () {
        \\  var ts = new TransformStream({
        \\    transform(c, ctl) { log('transform', c, 'ds', ctl.desiredSize); ctl.enqueue(c.toUpperCase()); },
        \\    flush(ctl) { log('flush'); ctl.enqueue('!'); }
        \\  });
        \\  var w = ts.writable.getWriter(), r = ts.readable.getReader();
        \\  await tick(2);
        \\  log('writer ds', w.desiredSize);
        \\  w.write('a').then(function () { log('write a done'); });
        \\  w.write('b').then(function () { log('write b done'); });
        \\  await tick(5);
        \\  log('nothing read yet; writer ds', w.desiredSize);
        \\  log('read', show(await r.read()));
        \\  await tick(5);
        \\  log('read', show(await r.read()));
        \\  w.close().then(function () { log('close done'); });
        \\  log('read', show(await r.read()));
        \\  log('read', show(await r.read()));
        \\  // terminate: the readable closes, the writable errors.
        \\  var ts2 = new TransformStream({ transform(c, ctl) { ctl.enqueue(c); ctl.terminate(); } });
        \\  var w2 = ts2.writable.getWriter(), r2 = ts2.readable.getReader();
        \\  w2.write('only');
        \\  log('t2 read', show(await r2.read()), show(await r2.read()));
        \\  try { await w2.closed; } catch (e) { log('t2 writable errored:', e.name); }
        \\  // A transform that throws errors both sides.
        \\  var ts3 = new TransformStream({ transform() { throw new Error('bad chunk'); } });
        \\  var w3 = ts3.writable.getWriter(), r3 = ts3.readable.getReader();
        \\  var rp3 = r3.read();
        \\  try { await w3.write(1); } catch (e) { log('t3 write rejects', e.message); }
        \\  try { await rp3; } catch (e) { log('t3 read rejects', e.message); }
        \\  // Cancelling the readable errors the writable (and calls cancel).
        \\  var ts4 = new TransformStream({ cancel(r) { log('t4 transformer cancel', r); } });
        \\  var w4 = ts4.writable.getWriter();
        \\  await ts4.readable.cancel('no more');
        \\  try { await w4.write(1); } catch (e) { log('t4 write rejects', e); }
        \\  // Aborting the writable errors the readable.
        \\  var ts5 = new TransformStream();
        \\  var r5 = ts5.readable.getReader();
        \\  await ts5.writable.abort('abandon');
        \\  try { await r5.read(); } catch (e) { log('t5 read rejects', e); }
        \\  // An identity transform with strategies; readableType/writableType are refused.
        \\  var ts6 = new TransformStream({}, { highWaterMark: 4 }, { highWaterMark: 2 });
        \\  var w6 = ts6.writable.getWriter();
        \\  await tick(2);
        \\  log('t6 writer ds', w6.desiredSize);
        \\  w6.write(1); w6.write(2); w6.write(3);
        \\  await tick(5);
        \\  log('t6 writer ds after 3', w6.desiredSize);
        \\  try { new TransformStream({ readableType: 'bytes' }); } catch (e) { log('readableType:', e.name); }
        \\  try { new TransformStream({ writableType: 'bytes' }); } catch (e) { log('writableType:', e.name); }
        \\  // pipeThrough a transform.
        \\  var res = [];
        \\  await ReadableStream.from(['x', 'y']).pipeThrough(new TransformStream({ transform(c, ctl) { ctl.enqueue(c + c); } })).pipeTo(new WritableStream({ write(c) { res.push(c); } }));
        \\  log('pipeThrough', res.join());
        \\  // A flush that rejects errors the readable.
        \\  var ts7 = new TransformStream({ flush() { return Promise.reject('flush failed'); } });
        \\  var r7 = ts7.readable.getReader();
        \\  try { await ts7.writable.close(); } catch (e) { log('t7 close rejects', e); }
        \\  try { await r7.read(); } catch (e) { log('t7 read rejects', e); }
        \\});
    ,
        \\writer ds 1
        \\nothing read yet; writer ds -1
        \\transform a ds 0
        \\read A
        \\write a done
        \\transform b ds 0
        \\read B
        \\flush
        \\write b done
        \\read !
        \\read done
        \\close done
        \\t2 read only done
        \\t2 writable errored: TypeError
        \\t3 write rejects bad chunk
        \\t3 read rejects bad chunk
        \\t4 transformer cancel no more
        \\t4 write rejects no more
        \\t5 read rejects abandon
        \\t6 writer ds 4
        \\t6 writer ds after 3 3
        \\readableType: RangeError
        \\writableType: RangeError
        \\pipeThrough xx,yy
        \\t7 close rejects flush failed
        \\t7 read rejects flush failed
    , false);
}

test "streams: async iteration cancels on break unless preventCancel, and from() takes arrays, generators and async generators" {
    try expectRun(
        \\T(async function () {
        \\  var mk = function (tag) {
        \\    var i = 0;
        \\    return new ReadableStream({ pull(c) { c.enqueue(tag + i++); }, cancel(r) { log(tag, 'cancelled', r); } });
        \\  };
        \\  var s1 = mk('a'), got = [];
        \\  for await (const v of s1) { got.push(v); if (got.length === 3) break; }
        \\  log('break', got.join(), 'locked', s1.locked);
        \\  var s2 = mk('b'); got = [];
        \\  for await (const v of s2.values({ preventCancel: true })) { got.push(v); if (got.length === 2) break; }
        \\  log('preventCancel', got.join(), 'locked', s2.locked);
        \\  var r2 = s2.getReader(); log('continues with', show(await r2.read()));
        \\  // An error ends the loop with the error, and releases the lock.
        \\  var s3 = new ReadableStream({ start(c) { c.enqueue(1); c.error(new Error('mid-stream')); } });
        \\  try { for await (const v of s3) log('never', v); } catch (e) { log('loop throws', e.message, 'locked', s3.locked); }
        \\  // next() calls queue behind each other; return() after done is done.
        \\  var it = ReadableStream.from([1, 2])[Symbol.asyncIterator]();
        \\  var ps = [it.next(), it.next(), it.next(), it.next()];
        \\  var rs = await Promise.all(ps);
        \\  log('queued nexts', rs.map(show).join());
        \\  log('return after done', JSON.stringify(await it.return('v')));
        \\  log('toStringTag', Object.prototype.toString.call(it), Object.getPrototypeOf(Object.getPrototypeOf(it)) === Object.getPrototypeOf(Object.getPrototypeOf(async function* () {}).prototype));
        \\  // from(): an array, a generator, an async generator, a string, and its cancel.
        \\  var collect = async function (s) { var a = []; for await (const v of s) a.push(v); return a.join(); };
        \\  log('array', await collect(ReadableStream.from([1, Promise.resolve(2), 3])));
        \\  log('generator', await collect(ReadableStream.from(function* () { yield 'x'; yield 'y'; }())));
        \\  log('async generator', await collect(ReadableStream.from(async function* () { yield 'p'; await null; yield 'q'; }())));
        \\  log('string', await collect(ReadableStream.from('hi')));
        \\  var fin = false;
        \\  var gs = ReadableStream.from(function* () { try { yield 1; yield 2; } finally { fin = true; } }());
        \\  var gr = gs.getReader(); await gr.read(); await gr.cancel('stop');
        \\  log('generator finally ran on cancel', fin);
        \\  try { ReadableStream.from(5); } catch (e) { log('not iterable:', e.name); }
        \\  var thrower = ReadableStream.from({ [Symbol.asyncIterator]() { return { next() { return Promise.reject(new Error('next failed')); } }; } });
        \\  try { await thrower.getReader().read(); } catch (e) { log('next rejects:', e.message); }
        \\});
    ,
        \\a cancelled undefined
        \\break a0,a1,a2 locked false
        \\preventCancel b0,b1 locked false
        \\continues with b2
        \\loop throws mid-stream locked false
        \\queued nexts 1,2,done,done
        \\return after done {"value":"v","done":true}
        \\toStringTag [object ReadableStream AsyncIterator] true
        \\array 1,2,3
        \\generator x,y
        \\async generator p,q
        \\string h,i
        \\generator finally ran on cancel true
        \\not iterable: TypeError
        \\next rejects: next failed
    , false);
}

test "streams: byte streams: enqueue to a default reader, BYOB reads with partial fills, respond, respondWithNewView, min, autoAllocateChunkSize, tee" {
    try expectRun(
        \\T(async function () {
        \\  var hex = function (v) { return Array.prototype.join.call(new Uint8Array(v.buffer, v.byteOffset, v.byteLength), '.'); };
        \\  // Enqueued bytes reach a default reader as Uint8Arrays; the chunk's buffer is transferred.
        \\  var c1;
        \\  var s1 = new ReadableStream({ type: 'bytes', start(c) { c1 = c; } });
        \\  var chunk = new Uint8Array([1, 2, 3]);
        \\  c1.enqueue(chunk);
        \\  log('enqueued buffer detached', chunk.buffer.detached, 'ds', c1.desiredSize);
        \\  var r1 = s1.getReader();
        \\  var x = await r1.read();
        \\  log('default read', x.value.constructor.name, hex(x.value));
        \\  c1.close();
        \\  log('then', show(await r1.read()));
        \\  // BYOB: a read is filled from the queue, partly; the rest stays queued.
        \\  var c2;
        \\  var s2 = new ReadableStream({ type: 'bytes', start(c) { c2 = c; } });
        \\  c2.enqueue(new Uint8Array([1, 2, 3, 4, 5]));
        \\  var r2 = s2.getReader({ mode: 'byob' });
        \\  var view = new Uint8Array(3);
        \\  x = await r2.read(view);
        \\  log('byob from queue', hex(x.value), 'given view detached', view.buffer.detached, 'same size buffer', x.value.buffer.byteLength);
        \\  x = await r2.read(new Uint8Array(8));
        \\  log('rest', hex(x.value), 'offset', x.value.byteOffset, 'length', x.value.length);
        \\  // respond(): the source writes into byobRequest.view.
        \\  var pulls = 0;
        \\  var s3 = new ReadableStream({
        \\    type: 'bytes',
        \\    pull(c) {
        \\      pulls++;
        \\      var v = c.byobRequest.view;
        \\      log('pull', pulls, 'view', v.byteOffset, v.byteLength);
        \\      v[0] = 10 * pulls; v[1] = 10 * pulls + 1;
        \\      c.byobRequest.respond(2);
        \\      log('request after respond', String(c.byobRequest));
        \\    }
        \\  });
        \\  var r3 = s3.getReader({ mode: 'byob' });
        \\  x = await r3.read(new Uint8Array(4));
        \\  log('respond', hex(x.value));
        \\  // min: the read waits for at least min elements, over several pulls.
        \\  x = await r3.read(new Uint8Array(6), { min: 5 });
        \\  log('min 5', hex(x.value), 'pulls', pulls);
        \\  // A Uint16Array read: element alignment.
        \\  x = await r3.read(new Uint16Array(2));
        \\  log('u16', x.value.constructor.name, x.value.length);
        \\  // respondWithNewView: a view on the same (transferred) buffer.
        \\  var s4 = new ReadableStream({
        \\    type: 'bytes',
        \\    pull(c) {
        \\      var v = c.byobRequest.view;
        \\      var nv = new Uint8Array(v.buffer, v.byteOffset, 2);
        \\      nv.set([7, 8]);
        \\      c.byobRequest.respondWithNewView(nv);
        \\    }
        \\  });
        \\  x = await s4.getReader({ mode: 'byob' }).read(new Uint8Array(5));
        \\  log('respondWithNewView', hex(x.value));
        \\  // autoAllocateChunkSize: a default reader's read gets a byobRequest.
        \\  var s5 = new ReadableStream({
        \\    type: 'bytes', autoAllocateChunkSize: 16,
        \\    pull(c) { var v = c.byobRequest.view; log('auto view', v.byteLength); v[0] = 42; c.byobRequest.respond(1); }
        \\  });
        \\  x = await s5.getReader().read();
        \\  log('auto read', hex(x.value), 'buffer', x.value.buffer.byteLength);
        \\  // Close with a pending BYOB read: the read ends with an empty view.
        \\  var c6;
        \\  var s6 = new ReadableStream({ type: 'bytes', start(c) { c6 = c; } });
        \\  var r6 = s6.getReader({ mode: 'byob' });
        \\  var p6 = r6.read(new Uint8Array(4));
        \\  await tick(2);
        \\  c6.close();
        \\  c6.byobRequest.respond(0);
        \\  x = await p6;
        \\  log('close pending', x.done, x.value.byteLength);
        \\  // Bad reads.
        \\  try { await new ReadableStream({ type: 'bytes' }).getReader({ mode: 'byob' }).read(new Uint8Array(0)); } catch (e) { log('empty view:', e.name); }
        \\  try { await new ReadableStream({ type: 'bytes' }).getReader({ mode: 'byob' }).read(new Uint8Array(2), { min: 3 }); } catch (e) { log('min too big:', e.name); }
        \\  try { new ReadableStream().getReader({ mode: 'byob' }); } catch (e) { log('byob on default stream:', e.name); }
        \\  try { new ReadableStream({ type: 'bytes' }, { size() { return 1; } }); } catch (e) { log('bytes with size:', e.name); }
        \\  // tee of a byte stream: each branch sees the bytes; BYOB on one branch.
        \\  var tee = H.fromBytes(new Uint8Array([5, 6, 7])).tee();
        \\  var ta = await tee[0].getReader({ mode: 'byob' }).read(new Uint8Array(8));
        \\  var tb = await tee[1].getReader().read();
        \\  log('byte tee', hex(ta.value), hex(tb.value), ta.value.buffer !== tb.value.buffer);
        \\});
    ,
        \\enqueued buffer detached true ds -3
        \\default read Uint8Array 1.2.3
        \\then done
        \\byob from queue 1.2.3 given view detached true same size buffer 3
        \\rest 4.5 offset 0 length 2
        \\pull 1 view 0 4
        \\request after respond null
        \\respond 10.11
        \\pull 2 view 0 6
        \\request after respond [object ReadableStreamBYOBRequest]
        \\pull 3 view 2 4
        \\request after respond [object ReadableStreamBYOBRequest]
        \\pull 4 view 4 2
        \\request after respond null
        \\min 5 20.21.30.31.40.41 pulls 4
        \\pull 5 view 0 4
        \\request after respond null
        \\u16 Uint16Array 1
        \\respondWithNewView 7.8
        \\auto view 16
        \\auto read 42 buffer 16
        \\close pending true 0
        \\empty view: TypeError
        \\min too big: RangeError
        \\byob on default stream: TypeError
        \\bytes with size: RangeError
        \\byte tee 5.6.7 5.6.7 true
    , false);
}

test "streams: text and compression streams, fromBytes and readAll, and the fetch layer's helpers" {
    try expectRun(
        \\T(async function () {
        \\  var collect = async function (s) { var a = []; for await (const v of s) a.push(v); return a; };
        \\  // A 3-byte character (U+20AC) split over two chunks, a BOM stripped once.
        \\  var tds = new TextDecoderStream();
        \\  log('decoder', tds.encoding, tds.fatal, tds.ignoreBOM);
        \\  var w = tds.writable.getWriter();
        \\  w.write(new Uint8Array([0xef, 0xbb, 0xbf, 0x61, 0xe2]));
        \\  w.write(new Uint8Array([0x82]));
        \\  w.write(new Uint8Array([0xac, 0x62, 0xef, 0xbb, 0xbf]).buffer);
        \\  w.close();
        \\  var parts = await collect(tds.readable);
        \\  log('decoded', parts.map(esc).join(' | '), parts.join('').length);
        \\  // A sequence cut off at the end becomes U+FFFD; fatal makes it an error.
        \\  var t2 = new TextDecoderStream(); var w2 = t2.writable.getWriter(); w2.write(new Uint8Array([0x41, 0xe2, 0x82])); w2.close();
        \\  log('truncated', esc((await collect(t2.readable)).join('')));
        \\  var t3 = new TextDecoderStream('utf-8', { fatal: true }); var w3 = t3.writable.getWriter(); w3.write(new Uint8Array([0xe2])); w3.close().catch(function () {});
        \\  try { await collect(t3.readable); } catch (e) { log('fatal:', e.name); }
        \\  var t4 = new TextDecoderStream(); var w4 = t4.writable.getWriter(); var rp = t4.readable.getReader().read();
        \\  try { await w4.write('not bytes'); } catch (e) { log('string chunk:', e.name); }
        \\  try { await rp; } catch (e) { log('readable errored:', e.name); }
        \\  // TextEncoderStream: strings in, UTF-8 out; a surrogate pair split over chunks.
        \\  var tes = new TextEncoderStream();
        \\  var we = tes.writable.getWriter();
        \\  we.write('aé'); we.write('\ud83d'); we.write('\ude00!'); we.write('\ud83d'); we.close();
        \\  var bytes = await collect(tes.readable);
        \\  log('encoded', tes.encoding, bytes.map(function (b) { return Array.prototype.join.call(b, '.'); }).join(' | '));
        \\  // fromBytes and readAll.
        \\  var fb = H.fromBytes(new Uint8Array([1, 2, 3]));
        \\  log('fresh: disturbed', H.isDisturbed(fb), 'locked', H.isLocked(fb));
        \\  var all = await H.readAll(fb);
        \\  log('readAll', all.constructor.name, all.join('.'), 'disturbed', H.isDisturbed(fb), 'locked', H.isLocked(fb));
        \\  log('empty', (await H.readAll(H.fromBytes(new Uint8Array(0)))).length);
        \\  var mixed = new ReadableStream({ start(c) { c.enqueue('hé'); c.enqueue(new Uint16Array([0x0201])); c.enqueue(new Uint8Array([9]).buffer); c.close(); } });
        \\  log('mixed', (await H.readAll(mixed)).join('.'));
        \\  var badc = new ReadableStream({ start(c) { c.enqueue(5); }, cancel(r) { log('bad chunk cancels:', r.name); } });
        \\  try { await H.readAll(badc); } catch (e) { log('bad chunk:', e.name); }
        \\  var locked = H.fromBytes(new Uint8Array([1])); locked.getReader();
        \\  try { await H.readAll(locked); } catch (e) { log('locked:', e.name); }
        \\  var errs = new ReadableStream({ start(c) { c.enqueue(new Uint8Array([1])); c.error(new Error('net')); } });
        \\  try { await H.readAll(errs); } catch (e) { log('errored:', e.message); }
        \\  log('not a stream', H.isDisturbed({}), H.isLocked(null));
        \\  // Compression streams over the natives (the test's natives reverse the bytes).
        \\  var cs = new CompressionStream('gzip');
        \\  var wc = cs.writable.getWriter(); wc.write(new Uint8Array([1, 2])); wc.write(new Uint8Array([3])); wc.close();
        \\  log('compressed', (await H.readAll(cs.readable)).join('.'));
        \\  var ds = new DecompressionStream('deflate-raw');
        \\  var wd = ds.writable.getWriter(); wd.write(new Uint8Array([0])); wd.close().catch(function () {});
        \\  try { await H.readAll(ds.readable); } catch (e) { log('corrupt:', e.name); }
        \\  try { new CompressionStream('brotli'); } catch (e) { log('brotli:', e.name); }
        \\});
    ,
        \\decoder utf-8 false false
        \\decoded a | <20ac>b<feff> 4
        \\truncated A<fffd>
        \\fatal: TypeError
        \\string chunk: TypeError
        \\readable errored: TypeError
        \\encoded utf-8 97.195.169 | 240.159.152.128.33 | 239.191.189
        \\fresh: disturbed false locked false
        \\readAll Uint8Array 1.2.3 disturbed true locked false
        \\empty 0
        \\mixed 104.195.169.1.2.9
        \\bad chunk cancels: TypeError
        \\bad chunk: TypeError
        \\locked: TypeError
        \\errored: net
        \\not a stream false false
        \\compressed 3.2.1
        \\corrupt: TypeError
        \\brotli: TypeError
    , false);
}

test "streams: brand checks, constructors that need new or are not constructible, tags, and nothing internal in sight" {
    try expectRun(
        \\T(async function () {
        \\  var names = ['ReadableStream', 'ReadableStreamDefaultReader', 'ReadableStreamDefaultController', 'ReadableStreamBYOBReader', 'ReadableByteStreamController', 'ReadableStreamBYOBRequest', 'WritableStream', 'WritableStreamDefaultWriter', 'WritableStreamDefaultController', 'TransformStream', 'TransformStreamDefaultController', 'ByteLengthQueuingStrategy', 'CountQueuingStrategy', 'TextEncoderStream', 'TextDecoderStream', 'CompressionStream', 'DecompressionStream'];
        \\  var bad = [];
        \\  names.forEach(function (n) {
        \\    var d = Object.getOwnPropertyDescriptor(globalThis, n);
        \\    if (!d || d.enumerable || !d.writable || !d.configurable) bad.push(n + ' descriptor');
        \\    var C = globalThis[n];
        \\    if (C.prototype[Symbol.toStringTag] !== n) bad.push(n + ' tag');
        \\    try { C(); bad.push(n + ' callable'); } catch (e) { if (!(e instanceof TypeError)) bad.push(n + ' call ' + e); }
        \\    Object.getOwnPropertyNames(C.prototype).forEach(function (k) {
        \\      if (k[0] === '_') bad.push(n + '.' + k);
        \\      if (Object.getOwnPropertyDescriptor(C.prototype, k).enumerable) bad.push(n + '.' + k + ' enumerable');
        \\    });
        \\  });
        \\  log('interfaces', names.length, 'problems', bad.join() || 'none');
        \\  ['ReadableStreamDefaultController', 'ReadableByteStreamController', 'ReadableStreamBYOBRequest', 'WritableStreamDefaultController', 'TransformStreamDefaultController'].forEach(function (n) {
        \\    try { new globalThis[n](); log(n, 'constructible'); } catch (e) { log(n, 'new:', e.name); }
        \\  });
        \\  try { new ReadableStreamDefaultReader({}); } catch (e) { log('reader of a non-stream:', e.name); }
        \\  // Wrong receivers: getters and methods throw; promise-returning methods reject.
        \\  try { ReadableStream.prototype.locked; } catch (e) { log('locked on the prototype:', e.name); }
        \\  try { ReadableStream.prototype.getReader.call(new WritableStream()); } catch (e) { log('getReader on a writable:', e.name); }
        \\  try { await ReadableStream.prototype.cancel.call({}); } catch (e) { log('cancel rejects:', e.name); }
        \\  try { await WritableStreamDefaultWriter.prototype.write.call({}, 1); } catch (e) { log('write rejects:', e.name); }
        \\  try { await ReadableStreamDefaultReader.prototype.closed; } catch (e) { log('closed getter rejects:', e.name); }
        \\  try { Object.getOwnPropertyDescriptor(TransformStream.prototype, 'readable').get.call(new ReadableStream()); } catch (e) { log('readable getter:', e.name); }
        \\  var rs = new ReadableStream(), ws = new WritableStream(), ts = new TransformStream();
        \\  var own = [rs, ws, ts, rs.getReader(), ws.getWriter(), new CountQueuingStrategy({ highWaterMark: 1 })].map(function (o) { return Object.getOwnPropertyNames(o).length + Object.getOwnPropertySymbols(o).length; });
        \\  log('own properties', own.join());
        \\  log('tags', String(ts), String(new TextDecoderStream()), Object.prototype.toString.call(ts.readable));
        \\  log('asyncIterator is values', ReadableStream.prototype[Symbol.asyncIterator] === ReadableStream.prototype.values);
        \\});
    ,
        \\interfaces 17 problems none
        \\ReadableStreamDefaultController new: TypeError
        \\ReadableByteStreamController new: TypeError
        \\ReadableStreamBYOBRequest new: TypeError
        \\WritableStreamDefaultController new: TypeError
        \\TransformStreamDefaultController new: TypeError
        \\reader of a non-stream: TypeError
        \\locked on the prototype: TypeError
        \\getReader on a writable: TypeError
        \\cancel rejects: TypeError
        \\write rejects: TypeError
        \\closed getter rejects: TypeError
        \\readable getter: TypeError
        \\own properties 0,0,0,0,0,0
        \\tags [object TransformStream] [object TextDecoderStream] [object ReadableStream]
        \\asyncIterator is values true
    , false);
}

test "streams: a pipe through a transform and a tee, collecting at every safe point, leaves no unhandled rejection behind" {
    try expectRun(
        \\T(async function () {
        \\  var n = 0, got = [];
        \\  var src = new ReadableStream({ pull(c) { if (n < 20) c.enqueue({ i: n++, pad: new Array(8).fill(n) }); else c.close(); } });
        \\  var [a, b] = src.tee();
        \\  var double = new TransformStream({ transform(ch, c) { c.enqueue(ch.i * 2); } }, undefined, new CountQueuingStrategy({ highWaterMark: 2 }));
        \\  var p1 = a.pipeThrough(double).pipeTo(new WritableStream({ write(x) { got.push(x); return null; } }, { highWaterMark: 3 }));
        \\  var count = 0;
        \\  for await (const x of b) count++;
        \\  await p1;
        \\  log('piped', got.length, got[19], 'teed', count);
        \\  // A failing pipe: the source errors, the destination is aborted. No stray rejection.
        \\  var ws = new WritableStream({ abort(r) { log('aborted', r); } });
        \\  try { await new ReadableStream({ start(c) { c.enqueue(1); }, pull(c) { c.error('oops'); } }).pipeTo(ws); } catch (e) { log('pipe rejects', e); }
        \\  var bytes = await H.readAll(H.fromBytes(new Uint8Array([4, 5, 6])).pipeThrough(new TransformStream()));
        \\  log('bytes through', bytes.join('.'));
        \\});
    ,
        \\piped 20 38 teed 20
        \\aborted oops
        \\pipe rejects oops
        \\bytes through 4.5.6
    , true);
}
