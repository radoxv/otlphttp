Module {
	name: 'otlphttp'
	description: 'Non-blocking OTLP/HTTP Protobuf traces and logs exporter for V with pre-construction byte reservation, caller-injected transport, RFC 9110 Retry-After, and bounded reply decompression'
	version: '0.1.1'
	license: 'MIT'
	author: 'Lukasz Radkiewicz'
	repo_url: 'https://github.com/radoxv/otlphttp'
	repo_branch: 'main'
	dependencies: [
		'https://github.com/radoxv/base',
		'https://github.com/radoxv/observe',
		'https://github.com/radoxv/codec',
		'https://github.com/radoxv/tasks',
	]
}
