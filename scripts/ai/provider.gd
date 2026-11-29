extends RefCounted
class_name AIProvider
## Which gateway answers, and what it can be asked for.
##
## There used to be one endpoint and one model id, and every fact about them
## was a constant in LLM. That was fine while the answer was "OpenCode Zen",
## and stopped being fine the moment a second gateway was worth having: the
## interesting differences between them are not the URL but what they can be
## asked to guarantee.
##
## The one that matters here is constrained decoding. A gateway that accepts a
## response_format of json_schema will not return malformed JSON, because the
## decoder cannot emit a token that breaks the schema. That removes the single
## worst failure this game has — a reply that is cut off mid-string is not a
## worse plan, it is no plan at all, and the recovery is a wasted forty seconds
## followed by the offline library.

const PROVIDERS := {
	# OpenAI-compatible chat completions. The base is fixed; the model id and
	# the key come from .env (CHAT_MODEL, CHAT_API_KEY) because they change
	# and they must not live in the source.
	"chat": {
		"endpoint": "https://chat-api.hetsaraiya.com/v1/chat/completions",
		"key_env": "CHAT_API_KEY",
		"model_env": "CHAT_MODEL",
		"default_model": "",
		"schema": "none",
		"max_tokens_field": "max_tokens",
		"reasoning": false,
		"label": "Chat API",
	},
	# Free, no card, and fast enough that the worker does not have to be sent
	# walking to hide the wait. gpt-oss-120b is on the free plan at 30 requests
	# a minute and supports strict structured outputs.
	#
	# The ceiling to watch is tokens per minute, not requests: 8K TPM against a
	# prompt that runs to three thousand tokens is roughly one order a minute
	# sustained. The archetype cache already absorbs most of that, and a plan
	# the town has seen before never leaves the machine.
	"groq": {
		"endpoint": "https://api.groq.com/openai/v1/chat/completions",
		"key_env": "GROQ_API_KEY",
		"model_env": "GROQ_MODEL",
		"default_model": "openai/gpt-oss-120b",
		"schema": "strict",
		"max_tokens_field": "max_completion_tokens",
		# gpt-oss IS a reasoning model and the reply carries a "reasoning"
		# block, but Groq's current API rejects the request outright if you
		# send a "reasoning" field back: it answers
		#   {"error":{"message":"property 'reasoning' is unsupported"}}
		# Verified against the live endpoint, both with and without. This was
		# true here and every order fell through to the offline library, so
		# the whole AI half of the game silently did nothing.
		#
		# It is a per-gateway capability, not a per-model one, which is why it
		# lives in this table and is checked by AIProvider.wants_reasoning().
		"reasoning": false,
		"label": "Groq",
	},
	# The original. Kept because it works, costs nothing, and is what the
	# deployed proxy already holds a key for — but it is slow (the better part
	# of a minute), it has no structured output, and its free models truncate.
	"orcarouter": {
		"endpoint": "https://api.orcarouter.ai/v1/chat/completions",
		"key_env": "ORCAROUTER_API_KEY",
		"model_env": "ORCAROUTER_MODEL",
		"default_model": "z-ai/glm-5.3-flash-free",
		"schema": "strict",
		"max_tokens_field": "max_tokens",
		# No "reasoning" field: tested live and the gateway is OpenAI-shaped,
		# so a reasoning key is the same refusal Groq gives. Whether the model
		# reasons is a different question and does not belong in the request.
		"reasoning": false,
		"label": "Orca Router",
	},
	"opencode": {
		"endpoint": "https://opencode.ai/zen/v1/chat/completions",
		"key_env": "OPENCODE_API_KEY",
		"model_env": "OPENCODE_MODEL",
		"default_model": "nemotron-3-ultra-free",
		"schema": "none",
		"max_tokens_field": "max_tokens",
		"reasoning": true,
		"label": "OpenCode Zen",
	},
	# Playtesting only: _tools/claude_bridge.py turns this into `claude -p`
	# on the server's own Claude Code login (haiku or sonnet). Local, so the
	# key is a placeholder; never ship a build that points here.
	"claudecode": {
		"endpoint": "http://127.0.0.1:8787/v1/chat/completions",
		"key_env": "CLAUDECODE_KEY",
		"model_env": "CLAUDECODE_MODEL",
		"default_model": "haiku",
		"schema": "strict",
		"max_tokens_field": "max_tokens",
		"reasoning": false,
		"label": "Claude Code (local)",
	},
	# Playtesting only: _tools/codex_bridge.py turns this into `codex exec`
	# on the server's own ChatGPT/Codex login (gpt-6-luna, ~3.5 s/reply).
	# Local, so the key is a placeholder; never ship a build that points here.
	"codex": {
		"endpoint": "http://127.0.0.1:8788/v1/chat/completions",
		"key_env": "CODEX_KEY",
		"model_env": "CODEX_MODEL",
		"default_model": "gpt-6-luna",
		"schema": "strict",
		"max_tokens_field": "max_tokens",
		"reasoning": false,
		"label": "Codex GPT-6 Luna (local)",
	},
	# No account, no daily cap: 10 requests/minute anonymously (40 with a
	# free token from token.llm7.io). The key "unused" is accepted. Measured
	# codestral-latest at ~1.2 s with valid JSON on a villager order.
	"llm7": {
		"endpoint": "https://api.llm7.io/v1/chat/completions",
		"key_env": "LLM7_API_KEY",
		"model_env": "LLM7_MODEL",
		"default_model": "codestral-latest",
		"schema": "none",
		"max_tokens_field": "max_tokens",
		"reasoning": false,
		"label": "LLM7",
	},
}

## Tried in this order when nothing has been named. The chat API first, once
## its key is actually in .env; then Orca Router, then the rest as before.
const PREFERENCE := ["chat", "orcarouter", "groq", "opencode"]


static func known(name: String) -> bool:
	return PROVIDERS.has(name)


static func of(name: String) -> Dictionary:
	return PROVIDERS.get(name, PROVIDERS["opencode"])


static func endpoint(name: String) -> String:
	return str(of(name)["endpoint"])


static func label(name: String) -> String:
	return str(of(name)["label"])


## Whether this gateway will hold the reply to a schema, and how hard.
##   "strict" — constrained decoding; the JSON cannot come back broken
##   "none"   — hope, a prompt, and a parser that tolerates prose
static func schema_mode(name: String) -> String:
	return str(of(name)["schema"])


## Older gateways call it max_tokens; newer ones renamed it when reasoning
## models made the old name ambiguous. One line here beats a wrong field name
## that silently caps the reply at the default.
static func token_field(name: String) -> String:
	return str(of(name)["max_tokens_field"])


## Whether this gateway understands the non-standard "reasoning" field.
## OpenAI-compatible servers reject a body that contains it.
static func wants_reasoning(name: String) -> bool:
	return bool(of(name).get("reasoning", false))
