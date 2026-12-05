--[[--
AJBK 网络与解析层。

纯函数、无 UI 依赖，可在 Trapper:dismissableRunInSubprocess 的子进程中运行
（返回值只含布尔/字符串/字符串数组，可被 LuaJIT 序列化传回）。
网络相关模块在函数内部惰性加载，保持插件启动轻量（低内存设备）。
--]]

local util = require("util")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

local AjbkNet = {}

-- 释义场景：非流式响应一次性到达，单次阻塞超时需覆盖生成时间；
-- 总超时兜底，期间用户可随时点按进度框取消（子进程被终止）。
local CHAT_BLOCK_TIMEOUT = 60
local CHAT_TOTAL_TIMEOUT = 90
-- 思考档位开启后，模型要先推理再吐正文，首字节可能要等一两分钟。
-- 这两组值只决定"等多久才判超时"，进度框随时可取消，所以宁松勿紧。
local CHAT_THINKING_BLOCK_TIMEOUT = 120
local CHAT_THINKING_TOTAL_TIMEOUT = 300
local MODELS_BLOCK_TIMEOUT = 15
local MODELS_TOTAL_TIMEOUT = 30

-- 单次响应体积上限。正常释义只有几百字；设上限是为了防止把 base_url 填成
-- 普通网页或别的接口时，一口气把几十兆 HTML 读进内存（256MB 设备上足以拖垮
-- reader），也防止慢速服务端长期占着内存。
local MAX_RESPONSE_BYTES = 1024 * 1024
-- /models 列表上限：个别聚合网关会返回上千个模型名，菜单一次渲染这么多项
-- 会明显卡顿，用户也找不到自己要的那个
local MAX_MODELS = 200

-- 内置默认值，不暴露为设置（需求决议 #5）：小响应 + 低温度，
-- 控制时延、流量与内存占用。4096 而非 1024：思考模型的推理 token 也计入
-- 这个额度，额度太小会出现"想完了、正文被挤空"；普通模型用不满，没有代价。
local MAX_TOKENS = 4096
local TEMPERATURE = 0.2

--- URL 工具 --------------------------------------------------------

--- 本机 / 局域网地址：这些地址上的 OpenAI 兼容服务（Ollama、LM Studio、
--- 自建 one-api）几乎都只开明文 HTTP，给它们补 https:// 等于必然握手失败。
local function isLocalHost(hostport)
    local host = hostport:match("^%[([^%]]+)%]") or hostport:match("^([^:]+)")
    if not host then
        return false
    end
    host = host:lower()
    if host == "localhost" or host == "::1" then
        return true
    end
    if host:match("^127%.") or host:match("^10%.") or host:match("^192%.168%.") then
        return true
    end
    local second = host:match("^172%.(%d+)%.")
    return second ~= nil and tonumber(second) >= 16 and tonumber(second) <= 31
end

--- 规范化用户填写的 API 根地址：
---   * 去空白与末尾斜杠；
---   * 没写协议时补协议：本机/内网补 http://，其余补 https://；
---   * 只接受 http/https，其他协议直接拒绝，免得把奇怪的东西送进 socket。
--- 返回 url；不合法时返回 nil, 错误说明。
function AjbkNet.normalizeBaseUrl(url)
    if type(url) ~= "string" then
        return nil, _("API 地址不能为空。")
    end
    url = util.trim((url:gsub("%s+", "")))
    if url == "" then
        return nil, _("API 地址不能为空。")
    end

    -- 协议少打一个斜杠（https:/host）时，后面的 "host" 会被当成主机名 "https:"，
    -- 于是用户拿到一个看起来成功、实际连不上的地址。这里直接点明笔误。
    local typo = url:match("^(%a[%w+.-]*):/([^/].*)$")
    if typo then
        return nil, T(_("API 地址格式不对：协议后面应该是 //，例如 https://api.example.com/v1（当前为 %1:/）。"),
            typo:lower())
    end

    local scheme, rest = url:match("^(%a[%w+.-]*)://(.*)$")
    if scheme then
        scheme = scheme:lower()
        if scheme ~= "http" and scheme ~= "https" then
            return nil, T(_("不支持的协议：%1://（只支持 http 与 https）。"), scheme)
        end
    else
        rest = url
    end

    local hostport = rest:match("^([^/]+)")
    if not hostport or hostport == "" then
        return nil, _("API 地址缺少主机名。")
    end
    -- 主机名只允许字母数字与 . - _（可带 :端口），或方括号包裹的 IPv6
    local host_ok = hostport:match("^[%w%.%-_]+$")
        or hostport:match("^[%w%.%-_]+%:%d+$")
        or hostport:match("^%[[%x:%.]+%]$")
        or hostport:match("^%[[%x:%.]+%]%:%d+$")
    if not host_ok then
        return nil, T(_("API 地址里的主机名不合法：%1"), hostport)
    end

    if not scheme then
        scheme = isLocalHost(hostport) and "http" or "https"
    end
    -- 用户常把文档里的完整 endpoint 直接粘进来。只去末尾斜杠的话，joinURL
    -- 会拼出 .../chat/completions/chat/completions（404），所以把已知端点
    -- 后缀剥掉，还原成根地址
    rest = rest:gsub("/+$", ""):gsub("/chat/completions$", ""):gsub("/models$", "")
    return ((scheme .. "://" .. rest):gsub("/+$", ""))
end

--- 拼接 base_url 与路径，兼容末尾带 / 的 base_url（Gemini 兼容层是活例）
function AjbkNet.joinURL(base_url, path)
    return (base_url:gsub("/+$", "")) .. "/" .. path
end

--- 思考参数映射 ----------------------------------------------------
--- AJBK 统一抽象为 off / low / medium / high，按提供商映射为具体参数。
--- 各家约定核实于 2026-09-29，详见 docs/技术调研.md §9.1。

function AjbkNet.buildThinkingParams(style, level)
    if style == "thinking_type" then
        -- 智谱 GLM / MiniMax / 火山方舟
        if level == "off" then
            return { thinking = { type = "disabled" } }
        end
        return { thinking = { type = "enabled" } }
    elseif style == "enable_thinking" then
        -- Qwen（百炼）/ SiliconFlow
        if level == "off" then
            return { enable_thinking = false }
        end
        return { enable_thinking = true }
    elseif style == "reasoning_effort" then
        -- OpenAI / Gemini 兼容层。关闭时不发参数：非推理模型本就不思考，
        -- o 系列无法真正关闭，靠 max_tokens 与进度框取消兜底。
        if level == "off" then
            return nil
        end
        return { reasoning_effort = level }
    elseif style == "openrouter_reasoning" then
        -- 注意 exclude:true 只是隐藏思维链、不省 token，这里用 enabled:false 真关
        if level == "off" then
            return { reasoning = { enabled = false } }
        end
        return { reasoning = { effort = level } }
    end
    -- model_choice（DeepSeek/Kimi，通过选模型控制）或未映射：不发参数
    return nil
end

--- 响应后处理 ------------------------------------------------------
--- 思考内容永不显示（需求决议）：只取 message.content，
--- 思考块与 Markdown 符号一律剥离，输出纯文本适配 e-ink 原生窗口。

--- 剥掉思考块：<think …>、<thinking>、<thought>、大小写混写，以及
--- gpt-oss 一类把 Harmony 通道原样透传的 <|channel|>analysis…<|message|>。
--- 不用 "<think>.-</think>" 这种模式：Lua 的 . 不跨行，而思考块几乎总是
--- 多行的，单条 gsub 只能吃掉开头那一行，整段推理会漏进释义里。
local function strip_tag_family(text, open_tag, close_tag)
    -- 用 lower 副本找位置、回原文切片：Lua 的 lower 只改 ASCII 字节，
    -- 长度不变，索引在两份字符串里通用，中文内容不受影响
    local lower = text:lower()
    -- 默认按 "<xxx" → "</xxx" 推闭合标签；<|begin_of_thought|> 这类
    -- 控制 token 的闭合写法不同，必须由调用方显式给出
    close_tag = close_tag or ("</" .. open_tag:sub(2))
    local out = {}
    local pos = 1
    while true do
        local start = lower:find(open_tag, pos, true)
        if not start then
            out[#out + 1] = text:sub(pos)
            break
        end
        out[#out + 1] = text:sub(pos, start - 1)
        -- 按层配对：模型偶尔会把思考过程再包一层（<think>a<think>b</think>c</think>），
        -- 只找第一个闭合标签会在正文里留下后半段思考内容
        local depth = 1
        local cursor = start
        local after
        while depth > 0 do
            -- "<think" 不会匹配到 "</think"：闭标签第二个字符是 /
            local nopen = lower:find(open_tag, cursor + 1, true)
            local nclose = lower:find(close_tag, cursor + 1, true)
            if not nclose then
                break -- 没有闭合标签：余下全是思考内容，整段丢弃
            end
            if nopen and nopen < nclose then
                depth = depth + 1
                cursor = nopen
            else
                depth = depth - 1
                cursor = nclose
                if depth == 0 then
                    local gt = text:find(">", nclose, true)
                    after = gt and (gt + 1) or (nclose + #close_tag)
                end
            end
        end
        if not after then
            break
        end
        pos = after
    end
    return table.concat(out)
end

local function stripThinkBlocks(text)
    -- Harmony 格式的思考段：analysis 是推理，final 才是答案。部分网关会把这些
    -- 特殊 token 原样透传（gpt-oss 经 Ollama / llama.cpp 时见过），必须整段丢弃；
    -- 只有 analysis 没有 final，说明后面全是推理，同样不能显示
    -- 不写死 "<|channel|>analysis<|message|>"：网关可能省略 <|message|>，
    -- 也可能在整段前面带上 <|start|>assistant，写死只删单一形态会漏前缀
    local analysis = "<|channel|>analysis"
    local final_tag = "<|channel|>final"
    local message_tag = "<|message|>"
    local a = text:find(analysis, 1, true)
    while a do
        local f = text:find(final_tag, a + #analysis, true)
        if not f then
            text = text:sub(1, a - 1) -- 只有推理没有答案：后面全部丢弃
            break
        end
        local rest = f + #final_tag
        -- final 之后允许紧跟一个可选的 <|message|>，答案从它后面开始
        if text:sub(rest, rest + #message_tag - 1) == message_tag then
            rest = rest + #message_tag
        end
        text = text:sub(1, a - 1) .. text:sub(rest)
        a = text:find(analysis, 1, true)
    end
    -- 清掉残留的 Harmony 控制 token：<|start|>assistant 整对先删，
    -- 否则只删 token 会把 "assistant" 这个词留在答案前面
    text = text:gsub("<|start|>assistant", "")
    text = text:gsub("<|start|>", ""):gsub("<|channel|>", "")
        :gsub("<|message|>", ""):gsub("<|end|>", "")

    text = strip_tag_family(text, "<think")
    text = strip_tag_family(text, "<thought")
    -- 少数推理端会用 <analysis>/<reasoning> 包思维链；这些词不会出现在
    -- 正常释义正文里，一律按思考块处理，宁可多剥不可漏
    text = strip_tag_family(text, "<analysis")
    text = strip_tag_family(text, "<reasoning")
    -- Kimi K2 一类模型的原始控制 token：思考段夹在 begin/end_of_thought 之间，
    -- 网关剥掉 token 却把推理正文留下时，只能靠这对标记整段丢弃
    text = strip_tag_family(text, "<|begin_of_thought|>", "<|end_of_thought|>")
    -- 模型偶尔只吐一个孤立的闭合标签（上一轮思考的尾巴、没有开标签），
    -- 配对循环根本没机会碰到它，只能在收尾时单独清掉
    text = text:gsub("</think[%w_%-]*>?", ""):gsub("</thought[%w_%-]*>?", "")
        :gsub("</analysis[%w_%-]*>?", ""):gsub("</reasoning[%w_%-]*>?", "")
    -- 兜底：任何 <|xxx|> 形态的控制 token 都不属于释义正文。词典内容不会
    -- 出现"尖括号+竖线"的组合，所以宁可全清，也不让残 token 混进查询窗
    return (text:gsub("<|[%w_]+|>", ""))
end

function AjbkNet.postProcess(text)
    if type(text) ~= "string" then
        return ""
    end
    text = stripThinkBlocks(text)
    -- 剥离常见 Markdown 符号
    text = text:gsub("%*%*", "")
    text = text:gsub("`+", "")
    -- 首行标题没有前置换行，得单独剥一次，否则 "# 释义" 会带着井号进查询窗
    text = text:gsub("^#+%s*", ""):gsub("\n#+%s*", "\n")
    -- 压缩空白：\n%s*\n+ 已经顺带吃掉"只含空格的行"，不用单独再跑一趟
    text = text:gsub("\n%s*\n+", "\n\n")
    -- 行尾空格：模型爱在【词条】后面垫两个空格做"对齐"，字典窗口里会变成
    -- 一段看不见的缩进，直接按行去掉
    text = text:gsub("[ \t]+\n", "\n"):gsub("[ \t]+$", "")
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    return text
end

--- 请求与解析 ------------------------------------------------------

local function extractApiError(decoded, raw)
    local function str(v)
        if type(v) == "string" then
            return v
        end
        if type(v) == "table" and type(v.message) == "string" then
            return v.message
        end
        return nil
    end
    -- 服务端有时会在 message 里回一整页 HTML，界面上撑爆提示框；两条路径都要截。
    -- 按字节硬切会把多字节汉字切成半个，界面上显示成乱码方块；
    -- 往回退到 UTF-8 起始字节（10xxxxxx 是续字节）再切。
    local function truncate(s)
        if #s <= 200 then
            return s
        end
        local cut = 200
        while cut > 1 and s:byte(cut + 1) and s:byte(cut + 1) >= 128
                and s:byte(cut + 1) < 192 do
            cut = cut - 1
        end
        return s:sub(1, cut) .. "…"
    end
    if type(decoded) == "table" then
        local e = str(decoded.error) or str(decoded.message) or str(decoded.msg)
        if e then
            return truncate(e)
        end
    end
    raw = raw or ""
    return #raw > 0 and truncate(raw) or _("（无响应内容）")
end

--- socket/http 的失败串是英文短标签（"closed"、"timeout"、"sink timeout"…），
--- 直接拼进提示框对用户毫无指导意义，翻成"该怎么办"。
local function describeNetError(err)
    local s = tostring(err or "")
    local low = s:lower()
    if low:find("sink timeout", 1, true) then
        return _("响应超时：服务端在总时限内没有把内容发完。")
    elseif low:find("too large", 1, true) then
        return _("响应过大（超过 1MB），已中止：这个地址可能不是 OpenAI 兼容接口。")
    elseif low:find("timeout", 1, true) then
        return _("连接超时：网络不通、地址写错，或设备刚休眠断网。")
    elseif low:find("refused", 1, true) then
        return _("连接被拒绝：服务地址或端口不对，或服务没在运行。")
    elseif low:find("closed", 1, true) or low:find("reset", 1, true) then
        return _("连接被对方断开。")
    elseif low:find("resolv", 1, true) or low:find("dns", 1, true) or low:find("no address", 1, true) then
        return _("域名解析失败：检查地址拼写与网络连接。")
    elseif low:find("wantread", 1, true) or low:find("wantwrite", 1, true) then
        return _("网络读写阻塞：可能信号弱，或服务端响应太慢。")
    elseif s == "" then
        return _("未知网络错误。")
    end
    return s
end

--- 解 JSON，失败返回 nil（调用方据此区分"服务端没给 JSON"与"JSON 里没字段"）
local function decodeJson(content)
    if type(content) ~= "string" or content == "" then
        return nil
    end
    local ok, decoded = pcall(require("json").decode, content)
    if ok and type(decoded) == "table" then
        return decoded
    end
    return nil
end

--- 发请求（http 与 https 都走这里）。
--- 返回 ok, 状态码, 响应正文；连接失败时返回 false, nil, 错误信息。
local function httpRequest(headers, url, body, block_timeout, total_timeout)
    local socketutil = require("socketutil")
    -- 用 socket.http 而不是 ssl.https：LuaSocket 的 http 模块会按 URL scheme
    -- 派发到 http 或 https（socketutil 已把 ssl.https 注册进 scheme 表），
    -- 而 ssl.https 会无条件 TLS 握手，碰到 http:// 的本地服务必挂。
    local http = require("socket.http")
    local ltn12 = require("ltn12")
    local sink_tbl = {}
    -- 包一层计数 sink：socketutil.table_sink 只管超时不管体积，收到多少屯多少，
    -- 末尾 table.concat 还要再整段复制一遍。sink 返回 nil 即可让 socket.http
    -- 中止传输，错误信息里会带上我们给的 "response too large"
    local table_sink = socketutil.table_sink(sink_tbl)
    local received = 0
    local sink = function(chunk, err)
        if chunk then
            received = received + #chunk
            if received > MAX_RESPONSE_BYTES then
                return nil, "response too large"
            end
        end
        return table_sink(chunk, err)
    end

    socketutil:set_timeout(block_timeout, total_timeout)
    -- http.request 可能抛异常（DNS 解析、TLS 握手、socket 层断言）。不 pcall
    -- 的话 reset_timeout 会被跳过，而 set_timeout 改的是 socket 全局超时，
    -- 于是 60/90 秒会残留给 KOReader 之后的所有网络请求。
    local req_ok, code_or_err
    local ok_call, call_err = pcall(function()
        req_ok, code_or_err = http.request{
            url = url,
            method = body and "POST" or "GET",
            headers = headers,
            source = body and ltn12.source.string(body) or nil,
            -- 必须是 socketutil.table_sink：总超时只在它里面生效，
            -- 用 ltn12.sink.table 会让 total_timeout 形同虚设
            sink = sink,
        }
    end)
    socketutil:reset_timeout()
    if not ok_call then
        return false, nil, T(_("网络请求异常：%1"), tostring(call_err))
    end
    if not req_ok then
        return false, nil, describeNetError(code_or_err)
    end
    return true, code_or_err, table.concat(sink_tbl)
end

local function authHeaders(headers, api_key)
    if api_key and api_key ~= "" then
        headers["Authorization"] = "Bearer " .. api_key
    end
    return headers
end

--- 发起一次释义请求。
--- 返回 ok(boolean), 成功时为释义纯文本 / 失败时为错误描述。
function AjbkNet.chatCompletion(provider, model, prompt_text, thinking)
    local JSON = require("json")

    local base_url, url_err = AjbkNet.normalizeBaseUrl(provider.base_url)
    if not base_url then
        return false, url_err
    end

    local thinking_params = AjbkNet.buildThinkingParams(provider.thinking_style, thinking)
    -- 档位为 off 时沿用紧凑超时；其余档位（含靠选模型思考的 model_choice）
    -- 一律放宽，免得"模型还在想、这边先判超时"
    local thinking_on = thinking ~= nil and thinking ~= "off"
    local block_timeout = thinking_on and CHAT_THINKING_BLOCK_TIMEOUT or CHAT_BLOCK_TIMEOUT
    local total_timeout = thinking_on and CHAT_THINKING_TOTAL_TIMEOUT or CHAT_TOTAL_TIMEOUT

    -- max_tokens / temperature 对多数模型合适，但 OpenAI o 系、gpt-5 一类
    -- 只接受默认采样参数，多传一个就 400。把"带参数"与"不带参数"都做成选项，
    -- 识别到相关报错就去掉重发一次，比让用户自己去猜哪里错了友好。
    local function makeBody(with_sampling, with_thinking)
        local b = {
            model = model,
            messages = {
                { role = "user", content = prompt_text },
            },
            stream = false,
        }
        if with_sampling then
            b.max_tokens = MAX_TOKENS
            b.temperature = TEMPERATURE
        end
        if with_thinking and thinking_params then
            for k, v in pairs(thinking_params) do
                b[k] = v
            end
        end
        return b
    end

    local function send(with_sampling, with_thinking)
        local ok_json, body = pcall(JSON.encode, makeBody(with_sampling, with_thinking))
        if not ok_json or type(body) ~= "string" then
            return nil, _("请求构造失败：无法序列化请求体。")
        end
        local headers = authHeaders({
            ["Content-Type"] = "application/json",
            ["Content-Length"] = tostring(#body),
        }, provider.api_key)
        local ok_req, code, content = httpRequest(headers,
            AjbkNet.joinURL(base_url, "chat/completions"), body,
            block_timeout, total_timeout)
        if not ok_req then
            return nil, T(_("网络请求失败：%1"), content)
        end
        return code, content
    end

    local code, content = send(true, true)
    if not code then
        return false, content
    end

    -- 400 基本只有一种原因：多传了服务端不认识的参数。之前只认
    -- max_tokens/temperature，于是"不认 thinking / enable_thinking /
    -- reasoning_effort"的兼容层（Ollama、部分自建网关）永远 400。
    if code == 400 and type(content) == "string" then
        local low = content:lower()
        local drop_sampling = low:find("max_tokens", 1, true)
            or low:find("max_completion_tokens", 1, true)
            or low:find("temperature", 1, true)
        -- reasoning_effort 含 "reasoning"、enable_thinking 含 "thinking"，
        -- 两个关键字足以覆盖全部思考参数
        local drop_thinking = low:find("thinking", 1, true)
            or low:find("reasoning", 1, true)
        if drop_sampling or drop_thinking then
            logger.dbg("AJBK: 400 与参数有关，去掉后重试 sampling="
                .. tostring(drop_sampling) .. " thinking=" .. tostring(drop_thinking))
            code, content = send(not drop_sampling, not drop_thinking)
            if not code then
                return false, content
            end
        end
    end

    if type(code) ~= "number" or code < 200 or code >= 300 then
        -- 先看状态码再看正文：502 常常是网关吐的 HTML，先 decode 只会把
        -- "网关挂了"报成"响应解析失败"，把用户引到错误方向
        return false, T(_("HTTP %1：%2"), code or "?", extractApiError(decodeJson(content), content))
    end

    local decoded = decodeJson(content)
    if not decoded then
        return false, T(_("HTTP %1：响应解析失败"), code or "?")
    end

    local choices = decoded.choices
    local choice = type(choices) == "table" and type(choices[1]) == "table"
        and choices[1] or nil
    local message = choice and choice.message or nil
    local out = message and message.content
    -- 思考字段名各家不统一：OpenAI / DeepSeek / Qwen 用 reasoning_content，
    -- OpenRouter 用 reasoning，Ollama 新版用 thinking。这些内容一律不显示，
    -- 但正文为空时要能区分"只有思考"和"真的没内容"
    local reasoning = message
        and (message.reasoning_content or message.reasoning or message.thinking)
    local only_thinking = _("模型只返回了思考内容，没有给出答案（思考可能用尽了输出额度）。\n建议在「AJBK → 思考模式」中选择关闭或降低档位，或更换模型。")
    if type(out) ~= "string" or out == "" then
        if type(reasoning) == "string" and reasoning ~= "" then
            return false, only_thinking
        end
        return false, T(_("HTTP %1：响应中没有内容"), code or "?")
    end
    -- 少数网关把思考原文同时塞进 reasoning_content 和 content。同一段文字
    -- 原样出现在正文里时删掉；长度下限避免把正常的一两个词误当思考
    if type(reasoning) == "string" and #reasoning >= 32 then
        local p = 1
        while true do
            local a, b = out:find(reasoning, p, true)
            if not a then
                break
            end
            out = out:sub(1, a - 1) .. out:sub(b + 1)
            p = a
        end
        if out == "" then
            return false, only_thinking
        end
    end

    local processed = AjbkNet.postProcess(out)
    if processed == "" then
        -- 正文全被判为思考块或 Markdown 符号：不能把空串当成功，
        -- 否则原生查询窗口会弹出一个空白条目，用户只会以为插件坏了
        return false, _("模型返回的内容为空（可能全是思考过程或格式符号）。\n建议关闭思考模式，或更换模型。")
    end
    -- 不读 finish_reason 的话，被 max_tokens 截断的回答会被当成完整答案：
    -- 用户看到的"句子说一半""解释突然中断"其实都是截断，提示一下即可
    if choice and choice.finish_reason == "length" then
        processed = processed .. "\n\n· " .. _("（回答被截断：已达到模型输出上限）")
    end
    return true, processed
end

--- 获取模型列表（GET {base}/models）。
--- 同时充当连接测试：成功即说明地址与 API Key 有效。
--- 返回 ok, 模型名数组或错误描述。
function AjbkNet.fetchModels(base_url, api_key)
    local url, url_err = AjbkNet.normalizeBaseUrl(base_url)
    if not url then
        return false, url_err
    end

    local ok_req, code, content = httpRequest(authHeaders({}, api_key),
        AjbkNet.joinURL(url, "models"), nil,
        MODELS_BLOCK_TIMEOUT, MODELS_TOTAL_TIMEOUT)
    if not ok_req then
        return false, T(_("网络请求失败：%1"), content)
    end

    if type(code) ~= "number" or code < 200 or code >= 300 then
        return false, T(_("HTTP %1：%2"), code or "?", extractApiError(decodeJson(content), content))
    end

    local decoded = decodeJson(content)
    if not decoded then
        return false, T(_("HTTP %1：响应解析失败"), code or "?")
    end

    local data = decoded.data
    if type(data) ~= "table" then
        data = decoded.models
    end
    local models = {}
    -- 重复项会在菜单里出现两个一模一样的选项，用户点哪个都"没反应"，
    -- 看起来像插件坏了；上限兜底是为了避免上千项一次渲染卡住菜单
    local seen = {}
    if type(data) == "table" then
        for _, item in pairs(data) do
            if #models >= MAX_MODELS then break end
            local id
            if type(item) == "table" then
                id = item.id or item.name or item.model
            elseif type(item) == "string" then
                id = item
            end
            if type(id) == "string" and id ~= "" and not seen[id] then
                seen[id] = true
                models[#models + 1] = id
            end
        end
    end
    table.sort(models)
    logger.dbg("AJBK fetchModels:", url, #models, "models")
    return true, models
end

return AjbkNet
