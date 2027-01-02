package bayt

import (
	"list"
	"regexp"
	"strings"
)

#hmrReaction: "none" | "native" | "restart" | {command: [string, ...string]}
#hmr: {
	native:  *false | bool
	code:    [...string]
	configs: [...string]
	assets:  [...string]
	tools:   [...string]
	docs:    [...string]
	reactions?: {
		code?:    #hmrReaction
		configs?: #hmrReaction
		assets?:  #hmrReaction
	}
}

_hmrBase: {
	g: string
	out: [
		if strings.HasSuffix(g, "/**/*") {strings.TrimSuffix(g, "/**/*")},
		if strings.HasSuffix(g, "/**") {strings.TrimSuffix(g, "/**")},
		if strings.HasSuffix(g, "/*") {strings.TrimSuffix(g, "/*")},
		g,
	][0]
}

#hmrCompose: {
	hmr:          #hmr
	workdir:      string
	sourcePrefix: *"../" | string
	let _hmr = hmr
	let _workdir = workdir
	let _sourcePrefix = sourcePrefix
	_reactions: {
		for category, default in {code: "native", configs: "native", assets: "restart"} {
			(category): [if _hmr.reactions != _|_ if _hmr.reactions[category] != _|_ {_hmr.reactions[category]}, default][0]
		}
	}
	let _rx = _reactions
	watch: list.Concat([
		for category in ["code", "configs", "assets"] {
			[for g in _hmr[category] {
				let glob = g
				let b = (_hmrBase & {g: glob}).out
				let r = _rx[category]
				path:         "\(_sourcePrefix)\(b)"
				target:       "\(_workdir)/\(b)"
				initial_sync: true
				if r == "native" || r == "none" {action: "sync"}
				if r == "restart" {action: "sync+restart"}
				if r.command != _|_ {action: "sync+exec", exec: command: r.command}
			}]
		},
		[for g in _hmr.tools {let glob = g, {action: "rebuild", path: "\(_sourcePrefix)\((_hmrBase & {g: glob}).out)"}}],
	])
}

#_hmrWatchPath: {
	g:       string
	exclude: *[] | [...string]
	let _g = g
	let _ex = exclude
	let _hasWildcard = regexp.Match("[*?\\[]", _g)
	let _isDir = _g == "." || _g == "./" || strings.HasSuffix(_g, "/")
	let _parts = [if _hasWildcard {regexp.FindSubmatch("^((?:[^/*?\\[]+/)*)(.*)$", _g)}, []][0]
	let _dirPrefix = [if len(_parts) >= 3 {strings.TrimSuffix(_parts[1], "/")}, ""][0]
	let _rem = [if len(_parts) >= 3 {_parts[2]}, ""][0]
	let _allUnder = _rem == "**" || _rem == "**/*"
	let _watchPath = [
		if _hasWildcard && _dirPrefix != "" {_dirPrefix},
		if _hasWildcard {"."},
		_g,
	][0]
	let _base = strings.TrimSuffix(strings.TrimPrefix(_watchPath, "./"), "/")
	let _rebasedEx = [
		for ex in _ex
		if _base == "" || _base == "." || strings.HasPrefix(ex, "\(_base)/") || strings.HasPrefix(ex, "**/") {
			[
				if _base == "" || _base == "." {ex},
				if strings.HasPrefix(ex, "\(_base)/") {strings.TrimPrefix(ex, "\(_base)/")},
				ex,
			][0]
		},
	]
	out: #watchPath & {
		path: _watchPath
		if _hasWildcard && !_allUnder {include: [_rem]}
		if (_isDir || _hasWildcard) && len(_rebasedEx) > 0 {exclude: _rebasedEx}
	}
}

#hmrProcessCompose: {
	hmr:      #hmr
	hasBuild: *false | bool
	exclude:  *[] | [...string]
	let _hmr = hmr
	let _exclude = exclude
	_reactions: {
		for category, default in {code: "native", configs: "native", assets: "restart"} {
			(category): [if _hmr.reactions != _|_ if _hmr.reactions[category] != _|_ {_hmr.reactions[category]}, default][0]
		}
	}
	let _rx = _reactions
	if len(_hmr.tools) > 0 && !hasBuild {
		_err: error("hmr.tools requires a build taskfile on the host; enable taskfile or clear hmr.tools")
	}
	restartPaths: list.Concat([
		for category in ["code", "configs", "assets"] if _rx[category] == "restart" {
			[for g in _hmr[category] {let _glob = g, (#_hmrWatchPath & {g: _glob, exclude: _exclude}).out}]
		},
	])
	rebuildPaths: [for g in _hmr.tools {let _glob = g, (#_hmrWatchPath & {g: _glob, exclude: _exclude}).out}]
	execRules: {
		for category in ["code", "configs", "assets"] if _rx[category].command != _|_ if len(_hmr[category]) > 0 {
			(category): {
				paths:   [for g in _hmr[category] {let _glob = g, (#_hmrWatchPath & {g: _glob, exclude: _exclude}).out}]
				command: _rx[category].command
			}
		}
	}
}
