package bayt

_hmrExample: #hmr & {
	code:    ["src/**/*"]
	configs: ["config/app.yaml"]
	assets:  ["public/**"]
	tools:   ["package.json"]
	docs:    ["docs/**"]
	reactions: {
		code: "restart"
		configs: command: ["server", "reload"]
		assets: "none"
	}
}
_hmrComposeCheck: (#hmrCompose & {hmr: _hmrExample, workdir: "/app"}).watch
_hmrComposeCheck: [
	{action: "sync+restart", path: "../src", target: "/app/src"},
	{action: "sync+exec", path: "../config/app.yaml", target: "/app/config/app.yaml", exec: command: ["server", "reload"]},
	{action: "sync", path: "../public", target: "/app/public"},
	{action: "rebuild", path: "../package.json"},
]
_hmrLegacy:        #hmr & {code: ["src"], configs: ["config"], assets: ["assets"], tools: [], docs: []}
_hmrLegacyCompose: (#hmrCompose & {hmr: _hmrLegacy, workdir: "/app"}).watch
_hmrLegacyCompose: [
	{action: "sync", path: "../src", target: "/app/src"},
	{action: "sync", path: "../config", target: "/app/config"},
	{action: "sync+restart", path: "../assets", target: "/app/assets"},
]
_hmrPCExample: #hmrProcessCompose & {
	hmr:      _hmrExample
	hasBuild: true
	exclude:  [".bayt/**", ".task/**"]
}
_hmrPCExampleCheck: {
	restartPaths: _hmrPCExample.restartPaths & [
		{path: "src"},
	]
	rebuildPaths: _hmrPCExample.rebuildPaths & [
		{path: "package.json"},
	]
	execRules: _hmrPCExample.execRules & {
		configs: {
			paths:   [{path: "config/app.yaml"}]
			command: ["server", "reload"]
		}
	}
}
_hmrPCLegacy: #hmrProcessCompose & {hmr: _hmrLegacy, exclude: [".bayt/**"]}
_hmrPCLegacyCheck: {
	restartPaths: _hmrPCLegacy.restartPaths & [{path: "assets"}]
	rebuildPaths: _hmrPCLegacy.rebuildPaths & []
	execRules:    close({})
}
_hmrPCGlob: #hmrProcessCompose & {
	hmr: {
		code: ["src/**/*.ts", "*.yaml", "**/*", "src/*/foo/**", "src/*", "cfg/app?.yaml", "cfg/[ab].yaml"]
		reactions: code: "restart"
	}
	exclude: [".bayt/**", "**/node_modules/**", "src/gen/**", "dist/**"]
}
_hmrPCGlobCheck: _hmrPCGlob.restartPaths & [
	{path: "src", include: ["**/*.ts"], exclude: ["**/node_modules/**", "gen/**"]},
	{path: ".", include: ["*.yaml"], exclude: [".bayt/**", "**/node_modules/**", "src/gen/**", "dist/**"]},
	{path: ".", exclude: [".bayt/**", "**/node_modules/**", "src/gen/**", "dist/**"]},
	{path: "src", include: ["*/foo/**"], exclude: ["**/node_modules/**", "gen/**"]},
	{path: "src", include: ["*"], exclude: ["**/node_modules/**", "gen/**"]},
	{path: "cfg", include: ["app?.yaml"], exclude: ["**/node_modules/**"]},
	{path: "cfg", include: ["[ab].yaml"], exclude: ["**/node_modules/**"]},
]
Tests: hmr: [_hmrComposeCheck, _hmrLegacyCompose, _hmrPCExampleCheck, _hmrPCLegacyCheck, _hmrPCGlobCheck]
