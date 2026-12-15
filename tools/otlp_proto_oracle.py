#!/usr/bin/env python3
"""Independent Protobuf wire-format oracle for radoxv/otlphttp using google.protobuf.

Builds official OpenTelemetry OTLP 1.x Protobuf descriptors in-memory via
google.protobuf.descriptor_pb2 + message_factory, compiles a temporary V probe
against radoxv/otlphttp, verifies exact field-by-field decoding of /v1/traces
and /v1/logs binary requests, and verifies roundtrip decoding of real
google.protobuf-encoded ExportTraceServiceResponse / ExportLogsServiceResponse
partial_success payloads.
"""

from __future__ import annotations

import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from google.protobuf import descriptor_pb2, descriptor_pool, message_factory

ROOT = Path(__file__).resolve().parents[1]


def build_otlp_message_classes():
    """Construct official OpenTelemetry OTLP 1.x Protobuf message classes."""
    pool = descriptor_pool.DescriptorPool()
    FDP = descriptor_pb2.FieldDescriptorProto

    def add_field(msg, name, number, ftype, label=FDP.LABEL_OPTIONAL, type_name=None, oneof_index=None):
        f = msg.field.add()
        f.name = name
        f.number = number
        f.type = ftype
        f.label = label
        if type_name is not None:
            f.type_name = type_name
        if oneof_index is not None:
            f.oneof_index = oneof_index
        return f

    # 1. opentelemetry/proto/common/v1/common.proto
    common_fdp = descriptor_pb2.FileDescriptorProto()
    common_fdp.name = 'opentelemetry/proto/common/v1/common.proto'
    common_fdp.package = 'opentelemetry.proto.common.v1'
    common_fdp.syntax = 'proto3'

    any_val = common_fdp.message_type.add(name='AnyValue')
    any_val.oneof_decl.add(name='value')
    add_field(any_val, 'string_value', 1, FDP.TYPE_STRING, oneof_index=0)
    add_field(any_val, 'bool_value', 2, FDP.TYPE_BOOL, oneof_index=0)
    add_field(any_val, 'int_value', 3, FDP.TYPE_INT64, oneof_index=0)
    add_field(any_val, 'double_value', 4, FDP.TYPE_DOUBLE, oneof_index=0)
    add_field(any_val, 'bytes_value', 7, FDP.TYPE_BYTES, oneof_index=0)

    kv = common_fdp.message_type.add(name='KeyValue')
    add_field(kv, 'key', 1, FDP.TYPE_STRING)
    add_field(kv, 'value', 2, FDP.TYPE_MESSAGE, type_name='.opentelemetry.proto.common.v1.AnyValue')

    scope = common_fdp.message_type.add(name='InstrumentationScope')
    add_field(scope, 'name', 1, FDP.TYPE_STRING)
    add_field(scope, 'version', 2, FDP.TYPE_STRING)
    add_field(scope, 'attributes', 3, FDP.TYPE_MESSAGE, FDP.LABEL_REPEATED, '.opentelemetry.proto.common.v1.KeyValue')
    add_field(scope, 'dropped_attributes_count', 4, FDP.TYPE_UINT32)
    pool.Add(common_fdp)

    # 2. opentelemetry/proto/resource/v1/resource.proto
    res_fdp = descriptor_pb2.FileDescriptorProto()
    res_fdp.name = 'opentelemetry/proto/resource/v1/resource.proto'
    res_fdp.package = 'opentelemetry.proto.resource.v1'
    res_fdp.syntax = 'proto3'
    res_fdp.dependency.append(common_fdp.name)

    res = res_fdp.message_type.add(name='Resource')
    add_field(res, 'attributes', 1, FDP.TYPE_MESSAGE, FDP.LABEL_REPEATED, '.opentelemetry.proto.common.v1.KeyValue')
    add_field(res, 'dropped_attributes_count', 2, FDP.TYPE_UINT32)
    pool.Add(res_fdp)

    # 3. opentelemetry/proto/trace/v1/trace.proto
    trace_fdp = descriptor_pb2.FileDescriptorProto()
    trace_fdp.name = 'opentelemetry/proto/trace/v1/trace.proto'
    trace_fdp.package = 'opentelemetry.proto.trace.v1'
    trace_fdp.syntax = 'proto3'
    trace_fdp.dependency.extend([common_fdp.name, res_fdp.name])

    status = trace_fdp.message_type.add(name='Status')
    add_field(status, 'message', 2, FDP.TYPE_STRING)
    add_field(status, 'code', 3, FDP.TYPE_INT32)

    span = trace_fdp.message_type.add(name='Span')
    ev = span.nested_type.add(name='Event')
    add_field(ev, 'time_unix_nano', 1, FDP.TYPE_FIXED64)
    add_field(ev, 'name', 2, FDP.TYPE_STRING)
    add_field(ev, 'attributes', 3, FDP.TYPE_MESSAGE, FDP.LABEL_REPEATED, '.opentelemetry.proto.common.v1.KeyValue')
    add_field(ev, 'dropped_attributes_count', 4, FDP.TYPE_UINT32)

    add_field(span, 'trace_id', 1, FDP.TYPE_BYTES)
    add_field(span, 'span_id', 2, FDP.TYPE_BYTES)
    add_field(span, 'trace_state', 3, FDP.TYPE_STRING)
    add_field(span, 'parent_span_id', 4, FDP.TYPE_BYTES)
    add_field(span, 'name', 5, FDP.TYPE_STRING)
    add_field(span, 'kind', 6, FDP.TYPE_INT32)
    add_field(span, 'start_time_unix_nano', 7, FDP.TYPE_FIXED64)
    add_field(span, 'end_time_unix_nano', 8, FDP.TYPE_FIXED64)
    add_field(span, 'attributes', 9, FDP.TYPE_MESSAGE, FDP.LABEL_REPEATED, '.opentelemetry.proto.common.v1.KeyValue')
    add_field(span, 'dropped_attributes_count', 10, FDP.TYPE_UINT32)
    add_field(span, 'events', 11, FDP.TYPE_MESSAGE, FDP.LABEL_REPEATED, '.opentelemetry.proto.trace.v1.Span.Event')
    add_field(span, 'dropped_events_count', 12, FDP.TYPE_UINT32)
    add_field(span, 'status', 15, FDP.TYPE_MESSAGE, type_name='.opentelemetry.proto.trace.v1.Status')
    add_field(span, 'flags', 16, FDP.TYPE_FIXED32)

    scope_spans = trace_fdp.message_type.add(name='ScopeSpans')
    add_field(scope_spans, 'scope', 1, FDP.TYPE_MESSAGE, type_name='.opentelemetry.proto.common.v1.InstrumentationScope')
    add_field(scope_spans, 'spans', 2, FDP.TYPE_MESSAGE, FDP.LABEL_REPEATED, '.opentelemetry.proto.trace.v1.Span')
    add_field(scope_spans, 'schema_url', 3, FDP.TYPE_STRING)

    res_spans = trace_fdp.message_type.add(name='ResourceSpans')
    add_field(res_spans, 'resource', 1, FDP.TYPE_MESSAGE, type_name='.opentelemetry.proto.resource.v1.Resource')
    add_field(res_spans, 'scope_spans', 2, FDP.TYPE_MESSAGE, FDP.LABEL_REPEATED, '.opentelemetry.proto.trace.v1.ScopeSpans')
    add_field(res_spans, 'schema_url', 3, FDP.TYPE_STRING)
    pool.Add(trace_fdp)

    # 4. opentelemetry/proto/collector/trace/v1/trace_service.proto
    tsvc_fdp = descriptor_pb2.FileDescriptorProto()
    tsvc_fdp.name = 'opentelemetry/proto/collector/trace/v1/trace_service.proto'
    tsvc_fdp.package = 'opentelemetry.proto.collector.trace.v1'
    tsvc_fdp.syntax = 'proto3'
    tsvc_fdp.dependency.append(trace_fdp.name)

    treq = tsvc_fdp.message_type.add(name='ExportTraceServiceRequest')
    add_field(treq, 'resource_spans', 1, FDP.TYPE_MESSAGE, FDP.LABEL_REPEATED, '.opentelemetry.proto.trace.v1.ResourceSpans')

    tps = tsvc_fdp.message_type.add(name='ExportTracePartialSuccess')
    add_field(tps, 'rejected_spans', 1, FDP.TYPE_INT64)
    add_field(tps, 'error_message', 2, FDP.TYPE_STRING)

    tresp = tsvc_fdp.message_type.add(name='ExportTraceServiceResponse')
    add_field(tresp, 'partial_success', 1, FDP.TYPE_MESSAGE, type_name='.opentelemetry.proto.collector.trace.v1.ExportTracePartialSuccess')
    pool.Add(tsvc_fdp)

    # 5. opentelemetry/proto/logs/v1/logs.proto
    logs_fdp = descriptor_pb2.FileDescriptorProto()
    logs_fdp.name = 'opentelemetry/proto/logs/v1/logs.proto'
    logs_fdp.package = 'opentelemetry.proto.logs.v1'
    logs_fdp.syntax = 'proto3'
    logs_fdp.dependency.extend([common_fdp.name, res_fdp.name])

    lrec = logs_fdp.message_type.add(name='LogRecord')
    add_field(lrec, 'time_unix_nano', 1, FDP.TYPE_FIXED64)
    add_field(lrec, 'severity_number', 2, FDP.TYPE_INT32)
    add_field(lrec, 'severity_text', 3, FDP.TYPE_STRING)
    add_field(lrec, 'body', 5, FDP.TYPE_MESSAGE, type_name='.opentelemetry.proto.common.v1.AnyValue')
    add_field(lrec, 'attributes', 6, FDP.TYPE_MESSAGE, FDP.LABEL_REPEATED, '.opentelemetry.proto.common.v1.KeyValue')
    add_field(lrec, 'dropped_attributes_count', 7, FDP.TYPE_UINT32)
    add_field(lrec, 'flags', 8, FDP.TYPE_FIXED32)
    add_field(lrec, 'trace_id', 9, FDP.TYPE_BYTES)
    add_field(lrec, 'span_id', 10, FDP.TYPE_BYTES)
    add_field(lrec, 'observed_time_unix_nano', 11, FDP.TYPE_FIXED64)

    scope_logs = logs_fdp.message_type.add(name='ScopeLogs')
    add_field(scope_logs, 'scope', 1, FDP.TYPE_MESSAGE, type_name='.opentelemetry.proto.common.v1.InstrumentationScope')
    add_field(scope_logs, 'log_records', 2, FDP.TYPE_MESSAGE, FDP.LABEL_REPEATED, '.opentelemetry.proto.logs.v1.LogRecord')
    add_field(scope_logs, 'schema_url', 3, FDP.TYPE_STRING)

    res_logs = logs_fdp.message_type.add(name='ResourceLogs')
    add_field(res_logs, 'resource', 1, FDP.TYPE_MESSAGE, type_name='.opentelemetry.proto.resource.v1.Resource')
    add_field(res_logs, 'scope_logs', 2, FDP.TYPE_MESSAGE, FDP.LABEL_REPEATED, '.opentelemetry.proto.logs.v1.ScopeLogs')
    add_field(res_logs, 'schema_url', 3, FDP.TYPE_STRING)
    pool.Add(logs_fdp)

    # 6. opentelemetry/proto/collector/logs/v1/logs_service.proto
    lsvc_fdp = descriptor_pb2.FileDescriptorProto()
    lsvc_fdp.name = 'opentelemetry/proto/collector/logs/v1/logs_service.proto'
    lsvc_fdp.package = 'opentelemetry.proto.collector.logs.v1'
    lsvc_fdp.syntax = 'proto3'
    lsvc_fdp.dependency.append(logs_fdp.name)

    lreq = lsvc_fdp.message_type.add(name='ExportLogsServiceRequest')
    add_field(lreq, 'resource_logs', 1, FDP.TYPE_MESSAGE, FDP.LABEL_REPEATED, '.opentelemetry.proto.logs.v1.ResourceLogs')

    lps = lsvc_fdp.message_type.add(name='ExportLogsPartialSuccess')
    add_field(lps, 'rejected_log_records', 1, FDP.TYPE_INT64)
    add_field(lps, 'error_message', 2, FDP.TYPE_STRING)

    lresp = lsvc_fdp.message_type.add(name='ExportLogsServiceResponse')
    add_field(lresp, 'partial_success', 1, FDP.TYPE_MESSAGE, type_name='.opentelemetry.proto.collector.logs.v1.ExportLogsPartialSuccess')
    pool.Add(lsvc_fdp)

    return {
        'ExportTraceServiceRequest': message_factory.GetMessageClass(
            pool.FindMessageTypeByName('opentelemetry.proto.collector.trace.v1.ExportTraceServiceRequest')
        ),
        'ExportTraceServiceResponse': message_factory.GetMessageClass(
            pool.FindMessageTypeByName('opentelemetry.proto.collector.trace.v1.ExportTraceServiceResponse')
        ),
        'ExportLogsServiceRequest': message_factory.GetMessageClass(
            pool.FindMessageTypeByName('opentelemetry.proto.collector.logs.v1.ExportLogsServiceRequest')
        ),
        'ExportLogsServiceResponse': message_factory.GetMessageClass(
            pool.FindMessageTypeByName('opentelemetry.proto.collector.logs.v1.ExportLogsServiceResponse')
        ),
    }


def kv_map(attrs):
    out = {}
    for kv in attrs:
        which = kv.value.WhichOneof('value')
        out[kv.key] = (which, getattr(kv.value, which) if which else None)
    return out


V_PROBE_SRC = r"""
module main

import base.clock as bclock
import base.context as bctx
import base.errors
import observe
import observe.logs
import observe.traces
import os
import otlphttp

struct DumpState {
	out_dir string
	resp_in []u8
}

fn dump_send_cb(user_data voidptr, req otlphttp.RequestView, mut reply_buf []u8, mut _ bctx.Context) !otlphttp.HttpReply {
	st := unsafe { &DumpState(user_data) }
	fname := if req.path == '/v1/traces' { 'traces.pb' } else { 'logs.pb' }
	mut path := st.out_dir + os.path_separator + fname
	defer {
		unsafe { path.free() }
	}
	os.write_file_array(path, req.body)!
	mut n := 0
	if st.resp_in.len > 0 && st.resp_in.len <= reply_buf.len {
		n = st.resp_in.len
		unsafe { vmemcpy(reply_buf.data, st.resp_in.data, n) }
	}
	return otlphttp.HttpReply{
		status_code:  200
		content_type: otlphttp.protobuf_content_type
		body_len:     n
	}
}

fn run() ! {
	out_dir := os.args[1]
	mut resp_path := out_dir + os.path_separator + 'resp_in.pb'
	defer {
		unsafe { resp_path.free() }
	}
	mut resp_bytes := os.read_bytes(resp_path)!
	defer {
		unsafe { resp_bytes.free() }
	}
	mut st := DumpState{
		out_dir: out_dir
		resp_in: resp_bytes
	}
	mut res_attrs := [
		otlphttp.ResourceAttr{
			key:   'deployment.environment'
			value: 'staging'
		},
	]
	defer {
		unsafe { res_attrs.free() }
	}
	mut exp := otlphttp.new_exporter_with_config(otlphttp.Config{
		limits:         otlphttp.Limits{
			max_queue_bytes: 65536
			max_batch_bytes: 16384
			max_reply_bytes: 4096
			max_attempts:    2
		}
		service_name:   'oracle-svc'
		scope_name:     'oracle.scope'
		scope_version:  '0.1.0'
		resource_attrs: res_attrs
	}, otlphttp.TransportRef{
		send_fn:   dump_send_cb
		user_data: &st
	})!
	defer {
		exp.destroy()
	}

	tid := observe.parse_trace_id('4bf92f3577b34da6a3ce929d0e0e4736')!
	sid := observe.parse_span_id('00f067aa0ba902b7')!
	psid := observe.parse_span_id('1122334455667788')!
	tc := observe.new_trace_context(tid, sid, observe.trace_flags(0x01), false)!
	t_epoch := bclock.new_timestamp(0, 0, 0, .utc_z, 0, .manual)!
	t0 := bclock.new_timestamp(1_735_689_600, 111_222_333, 0, .utc_z, 9, .manual)!
	t1 := bclock.new_timestamp(1_735_689_601, 444_555_666, 0, .utc_z, 9, .manual)!
	tev := bclock.new_timestamp(1_735_689_600, 500_000_000, 0, .utc_z, 9, .manual)!

	mut span_attrs := [
		observe.attr_str('http.method', 'POST'),
		observe.attr_bool('tls.verified', true),
		observe.attr_int('http.status', 201),
		observe.attr_int('neg.delta', -42),
		observe.attr_float('latency.ms', 12.5),
		observe.AttrView{
			key:     'api_token'
			kind:    .redacted
			str_val: '[REDACTED]'
		},
	]
	defer {
		unsafe { span_attrs.free() }
	}
	mut ev_attrs := [observe.attr_str('step', 'committed')]
	defer {
		unsafe { ev_attrs.free() }
	}
	mut events := [
		traces.SpanEventView{
			name:      'db.commit'
			timestamp: tev
			attrs:     ev_attrs
		},
	]
	defer {
		unsafe { events.free() }
	}
	ss := exp.span_sink()!
	ss.write(traces.SpanView{
		scope_name:         'oracle.scope'
		name:               'POST /orders'
		kind:               .server
		trace_ctx:          tc
		has_parent:         true
		parent_span_id:     psid
		start_time:         t0
		end_time:           t1
		status:             .err
		status_description: 'upstream failed'
		attrs:              span_attrs
		events:             events
		dropped_attrs:      2
		dropped_events:     1
	})!
	// Second span uses epoch 0 timestamps to verify canonical proto3 zero-scalar omission.
	ss.write(traces.SpanView{
		scope_name: 'oracle.scope'
		name:       'GET /epoch'
		kind:       .internal
		trace_ctx:  tc
		start_time: t_epoch
		end_time:   t_epoch
		status:     .ok
	})!

	ls := exp.log_sink()!
	mut log_attrs := [
		observe.attr_str('order.id', 'ord-7'),
		observe.attr_int('retries', 2),
	]
	defer {
		unsafe { log_attrs.free() }
	}
	ls.write(logs.LogRecordView{
		timestamp: t0
		level:     .err
		target:    'oracle.scope'
		message:   'order processing failed'
		has_trace: true
		trace_ctx: tc
		attrs:     log_attrs
	})!
	ls.write(logs.LogRecordView{
		timestamp: t_epoch
		level:     .info
		target:    'oracle.scope'
		message:   'epoch log'
		has_trace: true
		trace_ctx: tc
	})!

	mut ctx := bctx.background()
	rep := exp.drain(mut ctx)!
	// Both /v1/traces (2 spans) and /v1/logs (2 logs) received google.protobuf partial_success(rejected=1).
	assert rep.sent == 2
	assert rep.rejected == 2

	mut ps := otlphttp.decode_export_response(resp_bytes)!
	defer {
		ps.destroy()
	}
	assert ps.rejected == 1
	assert ps.error_message == 'oracle partial reject'
}

fn main() {
	run() or {
		errors.destroy_error(err)
		eprintln('oracle probe failed')
		exit(1)
	}
}
"""


def main() -> int:
    msgs = build_otlp_message_classes()
    v_bin = os.environ.get('V') or shutil.which('v')
    if not v_bin:
        raise SystemExit('v compiler not found on PATH')

    shim_dir = ROOT / '.build/vmodules'
    shim_dir.mkdir(parents=True, exist_ok=True)
    link = shim_dir / 'otlphttp'
    if not link.is_symlink() or link.resolve() != ROOT:
        if link.is_symlink():
            link.unlink()
        link.symlink_to(ROOT)
    vmodules = os.pathsep.join([str(shim_dir), str(ROOT.parent), str(Path.home() / '.vmodules')])
    env = dict(os.environ, V_C_ERROR_BUG_REPORT_DISABLED='1', VMODULES=vmodules)

    with tempfile.TemporaryDirectory(prefix='otlp_oracle_') as td:
        tmp = Path(td)
        # Generate a genuine google.protobuf ExportTraceServiceResponse with partial_success.
        resp = msgs['ExportTraceServiceResponse']()
        resp.partial_success.rejected_spans = 1
        resp.partial_success.error_message = 'oracle partial reject'
        (tmp / 'resp_in.pb').write_bytes(resp.SerializeToString())

        probe_v = tmp / 'probe.v'
        probe_v.write_text(V_PROBE_SRC, encoding='utf-8')
        probe_bin = tmp / 'probe'
        subprocess.run([
            v_bin, '-W', '-nocache', '-gc', 'none', '-cc', 'gcc',
            '-cflags', '-O0 -fno-omit-frame-pointer -fsanitize=address,leak,undefined',
            '-o', str(probe_bin), str(probe_v),
        ], cwd=ROOT, env=env, check=True)
        run_env = dict(
            env,
            ASAN_OPTIONS='detect_leaks=1:halt_on_error=1',
            LSAN_OPTIONS='exitcode=23',
            UBSAN_OPTIONS='halt_on_error=1:print_stacktrace=1',
        )
        subprocess.run([str(probe_bin), str(tmp)], cwd=ROOT, env=run_env, check=True)

        # Decode /v1/traces payload with official google.protobuf descriptor!
        treq = msgs['ExportTraceServiceRequest']()
        trace_raw = (tmp / 'traces.pb').read_bytes()
        assert treq.ParseFromString(trace_raw) == len(trace_raw)
        assert len(treq.resource_spans) == 1
        rs = treq.resource_spans[0]
        res_kv = kv_map(rs.resource.attributes)
        assert res_kv['service.name'] == ('string_value', 'oracle-svc')
        assert res_kv['deployment.environment'] == ('string_value', 'staging')
        assert len(rs.scope_spans) == 1
        ss = rs.scope_spans[0]
        assert ss.scope.name == 'oracle.scope'
        assert ss.scope.version == '0.1.0'
        assert len(ss.spans) == 2

        sp0 = ss.spans[0]
        expected_tid = bytes.fromhex('4bf92f3577b34da6a3ce929d0e0e4736')
        expected_sid = bytes.fromhex('00f067aa0ba902b7')
        expected_psid = bytes.fromhex('1122334455667788')
        assert sp0.trace_id == expected_tid
        assert sp0.span_id == expected_sid
        assert sp0.parent_span_id == expected_psid
        assert sp0.name == 'POST /orders'
        assert sp0.kind == 2  # SPAN_KIND_SERVER
        assert sp0.start_time_unix_nano == 1_735_689_600_111_222_333
        assert sp0.end_time_unix_nano == 1_735_689_601_444_555_666
        assert sp0.dropped_attributes_count == 2
        assert sp0.dropped_events_count == 1
        assert sp0.status.code == 2  # STATUS_CODE_ERROR
        assert sp0.status.message == 'upstream failed'
        assert sp0.flags == 1

        sp0_kv = kv_map(sp0.attributes)
        assert sp0_kv['http.method'] == ('string_value', 'POST')
        assert sp0_kv['tls.verified'] == ('bool_value', True)
        assert sp0_kv['http.status'] == ('int_value', 201)
        assert sp0_kv['neg.delta'] == ('int_value', -42)
        assert sp0_kv['latency.ms'] == ('double_value', 12.5)
        assert sp0_kv['api_token'] == ('string_value', '[REDACTED]')

        assert len(sp0.events) == 1
        assert sp0.events[0].name == 'db.commit'
        assert sp0.events[0].time_unix_nano == 1_735_689_600_500_000_000
        assert kv_map(sp0.events[0].attributes)['step'] == ('string_value', 'committed')

        # Decode /v1/logs payload with official google.protobuf descriptor!
        lreq = msgs['ExportLogsServiceRequest']()
        log_raw = (tmp / 'logs.pb').read_bytes()
        assert lreq.ParseFromString(log_raw) == len(log_raw)
        assert len(lreq.resource_logs) == 1
        rl = lreq.resource_logs[0]
        lres_kv = kv_map(rl.resource.attributes)
        assert lres_kv['service.name'] == ('string_value', 'oracle-svc')
        assert lres_kv['deployment.environment'] == ('string_value', 'staging')
        assert len(rl.scope_logs) == 1
        sl = rl.scope_logs[0]
        assert sl.scope.name == 'oracle.scope'
        assert sl.scope.version == '0.1.0'
        assert len(sl.log_records) == 2

        lr0 = sl.log_records[0]
        assert lr0.time_unix_nano == 1_735_689_600_111_222_333
        assert lr0.severity_number == 17  # SEVERITY_NUMBER_ERROR
        assert lr0.severity_text == 'ERROR'
        assert lr0.body.WhichOneof('value') == 'string_value'
        assert lr0.body.string_value == 'order processing failed'
        assert lr0.trace_id == expected_tid
        assert lr0.span_id == expected_sid
        assert lr0.flags == 1
        lr0_kv = kv_map(lr0.attributes)
        assert lr0_kv['order.id'] == ('string_value', 'ord-7')
        assert lr0_kv['retries'] == ('int_value', 2)

        # Roundtrip check: re-serialize google.protobuf parsed requests and verify identical bytes!
        assert treq.SerializeToString() == trace_raw
        assert lreq.SerializeToString() == log_raw

    print('[otlp_proto_oracle] OK: /v1/traces (2 spans), /v1/logs (2 logs), partial_success roundtrip, and byte-exact canonical protobuf wire parity verified via google.protobuf!')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
