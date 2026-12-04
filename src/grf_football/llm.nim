## The LLM client: credential ladder and transport, ported from
## `cogame-babel/src/babel/llm.nim` into the ctf-lineage server.
##
## coworld-ctf has no LLM client in its episode server (its campaign strategist
## is a platform-side feature that ships with the `coworld` package in
## Metta-AI/metta, not in the repo), so this module is the one piece of the
## parley/babel lineage grf-football carries across.
##
## Credentials, in order of preference:
##   COWORLD_LLM_ENDPOINT            - hosted sidecar
##   Bedrock bearer token            - local play
##   ANTHROPIC_API_KEY                - the key itself
##   ANTHROPIC_API_KEY_URI            - a URI holding the key
## With no credentials the client is `disabled` and every turn falls back
## instantly with NO network wait, so offline certification completes in
## seconds. That fallback is load-bearing.
##
## The decision happens in the GAME server, not the player container: the
## `anthropic_api_key` coworld secret is injected into the game pod, phase 60
## greps the GAME log for `falling back`, and keeping the control layer
## server-side is what makes the recorded action log reproducible with no
## network in the loop.

import
  std/[json, os, strutils],
  bitworld/runtime,
  curly,
  sim, directives

const
  AnthropicUrl = "https://api.anthropic.com/v1/messages"
  AnthropicVersion = "2023-06-01"
  BedrockAnthropicVersion = "bedrock-2023-05-31"

type
  LlmTransport* = enum
    ltNone, ltSidecar, ltBedrock, ltAnthropic

  LlmRequest* = object
    ## One prepared HTTP call. `decide.nim` collects both seats' requests and
    ## issues them as ONE parallel batch per turn.
    url*: string
    headers*: HttpHeaders
    body*: string

  LlmClient* = ref object
    curl*: Curly
    transport*: LlmTransport
    apiKey: string
    sidecarEndpoint: string
    bedrockEndpoint: string
    bedrockModels: seq[string]
    bedrockModel: int
    bedrockToken: string
    model*: string
    maxOutputTokens*: int
    disabled*: bool            ## true once credentials are known-unavailable.

proc resolveApiKey(): string =
  result = getEnv("ANTHROPIC_API_KEY").strip()
  if result.len > 0:
    return
  let uri = getEnv("ANTHROPIC_API_KEY_URI").strip()
  if uri.len == 0:
    return ""
  try:
    result = readCogameUri(uri, "ANTHROPIC_API_KEY_URI").strip()
  except CatchableError as error:
    echo "grf-football llm: failed to fetch ANTHROPIC_API_KEY_URI: ", error.msg
    result = ""

proc bedrockModelIds(): seq[string] =
  ## Bedrock inference-profile candidates, tried in order. BEDROCK_MODEL pins
  ## one; without it, fall through this list — model access is a per-account
  ## Marketplace subscription, so an id that works in one account 403s in
  ## another. Haiku leads: hosted Bedrock capacity is shared account-wide and
  ## the sonnet profiles run out of daily tokens first.
  let pinned = getEnv("BEDROCK_MODEL").strip()
  if pinned.len > 0:
    return @[pinned]
  # ONE candidate. The ladder fallback `us.anthropic.claude-sonnet-4-6` times
  # out on every sidecar call, so one throttle used to cascade into scripted
  # fallbacks for the rest of the episode (raid round 2, 2026-08-23). With a
  # single candidate a 429 fails FAST to the scripted layer for that turn and
  # the next turn tries again.
  @["us.anthropic.claude-haiku-4-5-20251001-v1:0"]

proc tryNextBedrockModel*(client: LlmClient, why: string): bool =
  if client.transport != ltBedrock or
      client.bedrockModel + 1 >= client.bedrockModels.len:
    return false
  client.bedrockModel.inc
  echo "grf-football llm: ", client.bedrockModels[client.bedrockModel - 1],
    " unusable (", why, "); falling back to ",
    client.bedrockModels[client.bedrockModel]
  true

proc bedrockUrl(client: LlmClient): string =
  client.bedrockEndpoint & "/model/" &
    client.bedrockModels[client.bedrockModel] & "/invoke"

proc newLlmClient*(config: GameConfig): LlmClient =
  result = LlmClient(
    model: config.model,
    maxOutputTokens: config.maxOutputTokens
  )
  let sidecarEndpoint = getEnv("COWORLD_LLM_ENDPOINT").strip()
  if sidecarEndpoint.len > 0:
    result.transport = ltSidecar
    result.sidecarEndpoint = sidecarEndpoint.strip(chars = {'/'}, leading = false)
    result.model = getEnv("COWORLD_LLM_MODEL", "anthropic/claude-haiku-5.5")
    result.curl = newCurly()
    return
  let
    bedrockEndpoint = getEnv("AWS_ENDPOINT_URL_BEDROCK_RUNTIME").strip()
    bedrockToken = getEnv("AWS_BEARER_TOKEN_BEDROCK").strip()
  if bedrockEndpoint.len > 0 or bedrockToken.len > 0:
    let region = getEnv("AWS_REGION", getEnv("AWS_DEFAULT_REGION", "us-west-2"))
    let endpoint =
      if bedrockEndpoint.len > 0: bedrockEndpoint
      else: "https://bedrock-runtime." & region & ".amazonaws.com"
    result.transport = ltBedrock
    result.bedrockEndpoint = endpoint.strip(chars = {'/'}, leading = false)
    result.bedrockModels = bedrockModelIds()
    result.bedrockToken = bedrockToken
    result.curl = newCurly()
    echo "grf-football llm: bedrock transport, url ", result.bedrockUrl
    return
  result.apiKey = resolveApiKey()
  if result.apiKey.len > 0:
    result.transport = ltAnthropic
    result.curl = newCurly()
    echo "grf-football llm: anthropic transport, model ", result.model
  else:
    result.transport = ltNone
    result.disabled = true
    echo "grf-football llm: no LLM credentials; LLM seats cannot run"

proc requestFor*(client: LlmClient, system, user: string, slot: int): LlmRequest =
  ## Builds one prepared call. Body shape copied from babel as is:
  ## `max_tokens` 900 (400 truncates), no `output_config.effort` on Haiku 4.5
  ## (it 400s on it), no `temperature` (an untested field on a Bedrock body).
  ##
  ## `output_config.effort` is sent on the ANTHROPIC path only, and there only
  ## when the model string names neither `haiku` nor `4-5`. The BEDROCK body
  ## never carries it at all -- deliberately stricter than the rule, for the
  ## same reason `temperature` was dropped: an untested field on a Bedrock body
  ## is a 400 in production, `bedrockModelIds()` leads with a haiku-4-5 profile
  ## where the rule forbids the field anyway, and the field only trims cost, so
  ## the conservative side of the trade costs nothing that matters.
  var body = %*{
    "max_tokens": client.maxOutputTokens,
    "system": system,
    "messages": [{"role": "user", "content": user}]
  }
  result.headers["content-type"] = "application/json"
  if client.transport == ltSidecar and slot >= 0:
    result.headers["X-Coworld-Player-Slot"] = $slot
  if client.transport == ltBedrock:
    # No `output_config` here: see the docstring.
    body["anthropic_version"] = %BedrockAnthropicVersion
    if client.bedrockToken.len > 0:
      result.headers["authorization"] = "Bearer " & client.bedrockToken
    result.url = client.bedrockUrl()
  elif client.transport == ltSidecar:
    body["model"] = %client.model
    if client.model == "anthropic/claude-haiku-5.5":
      body["thinking"] = %*{"type": "disabled"}
      let point = %*{"type": "array", "minItems": 2, "maxItems": 2, "items": {"type": "number"}}
      let cog = %*{"type": "object", "additionalProperties": false, "required": ["intent", "target"],
        "properties": {"id": {"type": "string"}, "intent": {"type": "string", "enum": ["press", "hold_shape", "make_run", "support", "drop_deep", "carry", "switch_play", "shadow"]},
          "target": point, "say": {"type": "string"}, "on_ball": {"type": "string", "enum": ["shoot", "pass_short", "pass_long", "pass_high", "dribble", "hold"]},
          "pass_to": {"type": "string"}, "sprint": {"type": "string", "enum": ["auto", "always", "never"]},
          "tackle": {"type": "string", "enum": ["auto", "never"]},
          "role": {"type": "string", "enum": ["striker", "winger", "playmaker", "anchor"]}}}
      body["output_config"] = %*{"format": {"type": "json_schema", "schema": {
        "type": "object", "additionalProperties": false, "required": ["cogs"],
        "properties": {"cogs": {"type": "array", "minItems": 1, "maxItems": 1, "items": cog},
          "note": {"type": "string"}}}}}
    result.headers["anthropic-version"] = AnthropicVersion
    result.url = client.sidecarEndpoint & "/v1/messages"
  else:
    body["model"] = %client.model
    if "haiku" notin client.model and "4-5" notin client.model:
      body["output_config"] = %*{"effort": "low"}
    result.headers["x-api-key"] = client.apiKey
    result.headers["anthropic-version"] = AnthropicVersion
    result.url = AnthropicUrl
  result.body = $body

proc errorDetail(text: string, maxRunes: int): string =
  ## Every quoted fragment of an HTTP body or of model text on this module's
  ## error paths becomes a `GrfFootballError` message, which `decide.nim` writes
  ## to the replay as `fallback.detail`. So it is truncated on RUNE boundaries,
  ## never by byte index (AGENTS.md rule 2, docs/RULES.md SS Determinism):
  ## `body` is whatever the endpoint sent and may be UTF-8, and a byte slice
  ## through a multi-byte character mangles it. Newlines become spaces first so
  ## the detail stays one quotable line -- `clipRunes` drops control characters
  ## outright, which would otherwise run two words together.
  clipRunes(text.multiReplace(("\r\n", " "), ("\n", " "), ("\r", " ")), maxRunes)

proc completionText*(client: LlmClient, code: int, body: string): string =
  ## Turns one HTTP response into the model's text, or raises with a short,
  ## quotable reason. Auth failures disable the client for the rest of the
  ## episode so no later turn pays another network wait.
  if code == 401 or code == 403:
    let detail = errorDetail(body, 400)
    if "Model access is denied" in body and
        client.tryNextBedrockModel("no model access"):
      raise newException(GrfFootballError, "bedrock model access denied: " & detail)
    client.disabled = true
    raise newException(GrfFootballError,
      "llm auth failed (" & $code & "): " & detail)
  if code == 429:
    let detail = errorDetail(body, 300)
    discard client.tryNextBedrockModel("throttled")
    raise newException(GrfFootballError, "llm throttled (429): " & detail)
  if code < 200 or code >= 300:
    raise newException(GrfFootballError, "llm error " & $code & ": " &
      errorDetail(body, 300))
  let payload = parseJson(body)
  if payload{"stop_reason"}.getStr() == "refusal":
    raise newException(GrfFootballError, "llm refusal")
  if not payload.hasKey("content"):
    raise newException(GrfFootballError, "llm reply has no content block")
  for contentBlock in payload["content"]:
    if contentBlock{"type"}.getStr() == "text":
      result.add(contentBlock{"text"}.getStr())
  if payload{"stop_reason"}.getStr() == "max_tokens" and '{' notin result:
    raise newException(GrfFootballError, "reply cut off at max_tokens before " &
      "any JSON: " & errorDetail(result, 160))

proc extractJsonObject*(text: string): JsonNode =
  ## Parses a single JSON object from a model response: either bare JSON or
  ## wrapped in one ordinary outer Markdown code fence (plain or `json`-tagged).
  ## Rejects surrounding prose, extra objects, unsupported fence tags, and
  ## non-object JSON.
  var body = text.strip()
  if body.len == 0:
    raise newException(GrfFootballError, "empty JSON response")
  if body.startsWith("```"):
    let firstNl = body.find('\n')
    if firstNl < 0:
      raise newException(GrfFootballError,
        "unterminated code fence: " & errorDetail(text, 160))
    let lang = body[3 ..< firstNl].strip().toLowerAscii()
    if lang.len > 0 and lang != "json":
      raise newException(GrfFootballError,
        "unsupported code fence language: " & errorDetail(lang, 40))
    let lastNl = body.rfind('\n')
    if lastNl <= firstNl:
      raise newException(GrfFootballError,
        "unterminated code fence: " & errorDetail(text, 160))
    if body[lastNl + 1 .. ^1].strip() != "```":
      raise newException(GrfFootballError,
        "unexpected text after code fence: " & errorDetail(text, 160))
    body = body[firstNl + 1 ..< lastNl].strip()
  try:
    result = parseJson(body)
  except CatchableError:
    raise newException(GrfFootballError,
      "invalid JSON object in response: " & errorDetail(text, 160))
  if result.kind != JObject:
    raise newException(GrfFootballError,
      "expected a JSON object: " & errorDetail(text, 160))
