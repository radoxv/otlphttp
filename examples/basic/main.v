module main

import base.clock as bclock
import base.context as bctx
import base.errors
import observe
import observe.logs
import observe.traces
import otlphttp
import time

struct CaptureState {
mut:
	trace_requests int
	log_requests   int
	total_bytes    int
}

fn demo_transport(user_data voidptr, req otlphttp.RequestView, mut _ []u8, mut _ bctx.Context) !otlphttp.HttpReply {
	mut st := unsafe { &CaptureState(user_data) }
	if req.path == '/v1/traces' {
		st.trace_requests++
	} else if req.path == '/v1/logs' {
		st.log_requests++
	}
	st.total_bytes += req.body.len
	return otlphttp.HttpReply{
		status_code:  200
		content_type: otlphttp.protobuf_content_type
		body_len:     0
	}
}

fn run() ! {
	wall := bclock.new_timestamp(1_735_689_600, 0, 0, .utc_z, 0, .manual)!
	mut mc := bclock.new_manual_clock(wall, 1_000_000)!
	defer {
		mc.destroy()
	}
	clk := observe.manual_clock_ref(mc)!

	mut id_gen := observe.new_id_generator(42)!
	defer {
		id_gen.destroy()
	}
	mut keys := ['password', 'token', 'secret']
	defer {
		unsafe { (&array(&keys)).free() }
	}
	mut red := observe.new_redactor(observe.RedactionConfig{
		policy:          errors.RedactionPolicy{
			sensitive_keys: keys
			replacement:    '[REDACTED]'
		}
		max_key_bytes:   64
		max_value_bytes: 256
		max_input_bytes: 1024
		value_overflow:  .truncate
	})!
	defer {
		red.destroy()
	}

	mut cap := CaptureState{}
	mut res_attrs := [
		otlphttp.ResourceAttr{
			key:   'deployment.environment'
			value: 'production'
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
			max_attempts:    3
		}
		service_name:   'orders-api'
		scope_name:     'orders.http'
		scope_version:  otlphttp.version
		resource_attrs: res_attrs
		clock:          clk
		jitter_seed:    7
	}, otlphttp.TransportRef{
		send_fn:   demo_transport
		user_data: &cap
	})!
	defer {
		exp.destroy()
	}

	mut tracer := traces.new_tracer(traces.TracerConfig{
		scope_name:          'orders.http'
		sampler:             traces.SamplerConfig{
			kind: .always_on
		}
		max_attrs_per_span:  8
		max_events_per_span: 4
		max_attrs_per_event: 4
		max_name_bytes:      128
		overflow:            .truncate
		redactor:            red.ref()!
		clock:               clk
		id_gen:              id_gen.ref()!
		sink:                exp.span_sink()!
	})!
	defer {
		tracer.destroy()
	}

	mut logger := logs.new_logger(logs.LoggerConfig{
		target:            'orders.http'
		min_level:         .info
		max_attrs:         8
		max_message_bytes: 256
		overflow:          .truncate
		redactor:          red.ref()!
		clock:             clk
		sink:              exp.log_sink()!
	})!
	defer {
		logger.destroy()
	}

	mut span := tracer.start_span('POST /orders', .server)!
	defer {
		span.destroy()
	}
	span.set_attr(observe.attr_str('http.route', '/orders'))!
	span.set_attr(observe.attr_str('api_token', 'raw-secret-token'))!
	tc := span.context()

	mut log_attrs := [
		observe.attr_str('order.id', 'ord-101'),
		observe.attr_str('user_password', 'raw-secret-password'),
	]
	defer {
		unsafe { log_attrs.free() }
	}
	logger.emit_with_trace(.info, tc, 'order accepted', log_attrs)!

	mc.advance(25 * time.millisecond)!
	span.set_status(.ok, '')!
	span.end()!

	mono_src := mc.monotonic_source()!
	mut drain_ctx := bctx.background_with_clock(mono_src)!
	rep := exp.drain(mut drain_ctx)!
	assert rep.sent == 2
	assert rep.rejected == 0
	assert rep.dropped_local == 0
	assert rep.pending_bytes == 0
	assert cap.trace_requests == 1
	assert cap.log_requests == 1
	assert cap.total_bytes > 0
}

fn main() {
	run() or {
		errors.destroy_error(err)
		eprintln('otlphttp basic example failed')
		exit(1)
	}
	println('otlphttp basic example OK')
}
