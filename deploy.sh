#!/usr/bin/env bash
# 部署入口：由 git-deploy-gateway（或本机手动）在 main 提交后刷新旁路由 OpenClash 订阅与规则提供者。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OPENCLASH_API="${OPENCLASH_API:-http://127.0.0.1:9090}"

load_env_file() {
  local file_path="$1"
  [ -r "$file_path" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -z "$line" ] && continue
    case "$line" in
      \#*) continue ;;
      export[[:space:]]*)
        line="${line#export}"
        line="${line#"${line%%[![:space:]]*}"}"
        ;;
    esac
    case "$line" in
      *=*)
        local key="${line%%=*}"
        local val="${line#*=}"
        key="${key%"${key##*[![:space:]]}"}"
        val="${val#"${val%%[![:space:]]*}"}"
        if [[ "$val" == \"*\" && "$val" == *\" && ${#val} -ge 2 ]]; then
          val="${val:1:${#val}-2}"
        elif [[ "$val" == \'*\' && "$val" == *\' && ${#val} -ge 2 ]]; then
          val="${val:1:${#val}-2}"
        fi
        case "$key" in
          ROUTER_IP|ROUTER_USER|ROUTER_PASSWORD|ROUTER_PORT|ROUTER_SSH_KEY|OPENCLASH_API|CLASH_RULE_DEPLOY_SHA)
            if [ -z "${!key:-}" ]; then
              printf -v "$key" '%s' "$val"
            fi
            ;;
        esac
        ;;
    esac
  done < "$file_path"
}

for candidate in \
  "${DEPLOY_ENV_FILE:-}" \
  "${SCRIPT_DIR}/.env" \
  "/vol1/1000/docker/.router-deploy.env" \
  "${HOME:-}/.agents/.env" \
  "/Volumes/nfs/scripts/codex/.env"
do
  [ -n "$candidate" ] || continue
  load_env_file "$candidate"
done

ROUTER_PORT="${ROUTER_PORT:-22}"
if [[ ! "$OPENCLASH_API" =~ ^http://127\.0\.0\.1:[0-9]{1,5}$ ]]; then
  echo "[deploy] 错误：OPENCLASH_API 格式非法（必须是本机地址）" >&2
  exit 2
fi

missing=()
[ -z "${ROUTER_IP:-}" ] && missing+=("ROUTER_IP")
[ -z "${ROUTER_USER:-}" ] && missing+=("ROUTER_USER")
if [ "${#missing[@]}" -gt 0 ]; then
  echo "[deploy] 错误：缺少路由器连接配置 (${missing[*]})。请配置 /vol1/1000/docker/.router-deploy.env 或环境文件。" >&2
  exit 1
fi

SSH_OPTS=(
  -p "$ROUTER_PORT"
  -o StrictHostKeyChecking=accept-new
  -o ConnectTimeout=10
  -o ServerAliveInterval=15
  -o ServerAliveCountMax=3
)

run_router_ssh() {
  local remote_cmd="$1"
  if [ -n "${ROUTER_SSH_KEY:-}" ] && [ -r "$ROUTER_SSH_KEY" ]; then
    ssh "${SSH_OPTS[@]}" -i "$ROUTER_SSH_KEY" -o BatchMode=yes -o IdentitiesOnly=yes \
      "${ROUTER_USER}@${ROUTER_IP}" "$remote_cmd"
  elif [ -n "${ROUTER_PASSWORD:-}" ]; then
    if ! command -v sshpass >/dev/null 2>&1; then
      echo "[deploy] 错误：缺少 sshpass 且未提供可读 SSH 私钥，无法连接旁路由。" >&2
      exit 1
    fi
    SSHPASS="$ROUTER_PASSWORD" sshpass -e ssh "${SSH_OPTS[@]}" \
      -o PreferredAuthentications=password,keyboard-interactive \
      -o PubkeyAuthentication=no \
      "${ROUTER_USER}@${ROUTER_IP}" "$remote_cmd"
  else
    echo "[deploy] 错误：缺少 ROUTER_PASSWORD 且未提供可读 ROUTER_SSH_KEY。" >&2
    exit 1
  fi
}

TARGET_SHA="${CLASH_RULE_DEPLOY_SHA:-$(git -C "$SCRIPT_DIR" rev-parse --short HEAD)}"
if [[ ! "$TARGET_SHA" =~ ^[0-9a-fA-F]{7,40}$ ]]; then
  echo "[deploy] 错误：无法解析合法的 Git 提交 SHA (${TARGET_SHA})。" >&2
  exit 1
fi
SHORT_SHA="${TARGET_SHA:0:7}"

echo "[deploy] 开始刷新旁路由 (${ROUTER_IP}) OpenClash 配置与规则集，目标提交: ${SHORT_SHA}"

REMOTE_SCRIPT=$(cat <<'REMOTE_EOF'
set -eu
SHORT_SHA="$1"
API_BASE="$2"

cfg_path="$(uci -q get openclash.config.config_path || true)"
if [ -z "$cfg_path" ]; then
  echo "[router] 错误：未配置 openclash.config.config_path" >&2
  exit 1
fi
cfg_name="${cfg_path##*/}"
cfg_name="${cfg_name%.yaml}"

lua - "$SHORT_SHA" <<'LUA_EOF'
local short_sha = arg[1]
local sys = require "luci.sys"
local url = sys.exec("uci -q get openclash.@config_subscribe[0].custom_template_url"):gsub("%s+$", "")
if url == "" then
  io.stderr:write("[router] 错误：openclash.@config_subscribe[0].custom_template_url 为空\n")
  os.exit(1)
end
url = url:gsub("^x27", ""):gsub("x27$", "")
local new_url, count = url:gsub("codex_cache=[^&]*", "codex_cache=" .. short_sha)
if count == 0 then
  local sep = url:find("?", 1, true) and "&" or "?"
  new_url = url .. sep .. "codex_cache=" .. short_sha
end
local sq = string.char(39)
local cmd = "uci set openclash.@config_subscribe[0].custom_template_url="
  .. sq .. new_url:gsub(sq, sq .. "\\" .. sq .. sq) .. sq
  .. " && uci commit openclash"
local rc = os.execute(cmd)
if rc ~= 0 then
  io.stderr:write("[router] 错误：更新 custom_template_url 失败\n")
  os.exit(1)
end
print("[router] 已更新模板缓存参数 codex_cache=" .. short_sha)
LUA_EOF

log_before=0
if [ -f /tmp/openclash.log ]; then
  log_before="$(wc -l < /tmp/openclash.log)"
fi

echo "[router] 执行 /usr/share/openclash/openclash.sh (${cfg_name})..."
/usr/share/openclash/openclash.sh "$cfg_name" >/dev/null 2>&1 || true

if [ -f /tmp/openclash.log ]; then
  new_logs="$(tail -n +"$((log_before + 1))" /tmp/openclash.log | sed -E 's/token=[^& ]+/token=REDACTED/g; s/token%3D[^& ]+/token%3DREDACTED/g')"
  if printf '%s\n' "$new_logs" | grep -qE "Download Failed|Subscribed Failed|Update Error"; then
    echo "[router] 错误：OpenClash 配置订阅下载或更新失败：" >&2
    printf '%s\n' "$new_logs" | grep -E "Download Failed|Subscribed Failed|Update Error|HTTP status" >&2 || true
    exit 1
  fi
fi

api_ready=0
i=0
while [ "$i" -lt 25 ]; do
  if curl -fsS --connect-timeout 2 --max-time 3 "${API_BASE}/version" >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  i=$((i + 1))
  sleep 2
done
if [ "$api_ready" -ne 1 ]; then
  echo "[router] 错误：等待 Mihomo 控制面 (${API_BASE}/version) 超时" >&2
  exit 1
fi

lua - "$API_BASE" <<'LUA_EOF'
local api = arg[1]
local sys = require "luci.sys"
local json = require "luci.jsonc"

local function urlencode(s)
  return (s:gsub("([^%w%-%_%.%~])", function(c)
    return string.format("%%%02X", string.byte(c))
  end))
end

local failed = 0
for _, kind in ipairs({"proxies", "rules"}) do
  local raw = sys.exec("curl -fsS --connect-timeout 2 --max-time 10 " .. api .. "/providers/" .. kind)
  local data = json.parse(raw or "")
  if not (data and data.providers) then
    io.stderr:write("[router] 错误：无法解析 /providers/" .. kind .. "\n")
    os.exit(1)
  end
  local ok_cnt, total_cnt = 0, 0
  for name, info in pairs(data.providers) do
    if info.vehicleType == "HTTP" then
      total_cnt = total_cnt + 1
      local url = api .. "/providers/" .. kind .. "/" .. urlencode(name)
      local code = sys.exec("curl -sS -o /dev/null -w %{http_code} --connect-timeout 2 --max-time 25 -X PUT '" .. url .. "'")
      if code == "200" or code == "204" then
        ok_cnt = ok_cnt + 1
      else
        failed = failed + 1
        io.stderr:write(string.format("[router] provider 刷新失败: %s/%s (HTTP %s)\n", kind, name, tostring(code)))
      end
    end
  end
  print(string.format("[router] HTTP %s 刷新完成: %d/%d", kind, ok_cnt, total_cnt))
end
if failed > 0 then
  os.exit(1)
end
LUA_EOF

sleep 2

lua - "$API_BASE" <<'LUA_EOF'
local api = arg[1]
local sys = require "luci.sys"
local json = require "luci.jsonc"

local prov_raw = sys.exec("curl -fsS --connect-timeout 2 --max-time 10 " .. api .. "/providers/rules")
local prov = json.parse(prov_raw or "")
local cw = prov and prov.providers and prov.providers.custom_warp
if not cw or (tonumber(cw.ruleCount) or 0) <= 0 or tostring(cw.updatedAt or "") == "" then
  io.stderr:write("[router] 错误：custom_warp rule provider 未就绪\n")
  os.exit(1)
end

local rules_raw = sys.exec("curl -fsS --connect-timeout 2 --max-time 10 " .. api .. "/rules")
local rules_data = json.parse(rules_raw or "")
local rules = rules_data and rules_data.rules
if not rules then
  io.stderr:write("[router] 错误：无法读取 Mihomo /rules\n")
  os.exit(1)
end

local idx = {}
local target = {}
for i, r in ipairs(rules) do
  if r.type == "RuleSet" and r.payload and idx[r.payload] == nil then
    idx[r.payload] = i
    target[r.payload] = r.proxy
  end
end

local required_warp = {"custom_warp", "GoogleFCM (Domain)", "Google (Domain)"}
for _, k in ipairs(required_warp) do
  if not idx[k] then
    io.stderr:write("[router] 错误：/rules 缺少规则集 " .. k .. "\n")
    os.exit(1)
  end
  if not tostring(target[k]):find("WARP节点", 1, true) then
    io.stderr:write("[router] 错误：" .. k .. " 未指向 WARP节点，实际为 " .. tostring(target[k]) .. "\n")
    os.exit(1)
  end
end

local yt = idx["YouTube (Domain)"]
local media = idx["GlobalMedia (Domain)"]
assert(yt and media, "missing YouTube or GlobalMedia rule index")
assert(idx["custom_warp"] < yt, "custom_warp must precede YouTube")
assert(yt < idx["GoogleFCM (Domain)"] and idx["GoogleFCM (Domain)"] < idx["Google (Domain)"] and idx["Google (Domain)"] < media,
  "YouTube/Google rule ordering mismatch")

print(string.format(
  "[router] 校验通过: custom_warp(rules=%d, idx=%d, updatedAt=%s), YouTube(idx=%d), GoogleFCM(idx=%d), Google(idx=%d)",
  tonumber(cw.ruleCount) or 0, idx["custom_warp"], tostring(cw.updatedAt), yt, idx["GoogleFCM (Domain)"], idx["Google (Domain)"]
))
LUA_EOF
REMOTE_EOF
)

printf -v Q_SHA '%q' "$SHORT_SHA"
printf -v Q_API '%q' "$OPENCLASH_API"
printf '%s\n' "$REMOTE_SCRIPT" | run_router_ssh "sh -s -- ${Q_SHA} ${Q_API}"

echo "[deploy] 旁路由 OpenClash 刷新与校验完成（提交 ${SHORT_SHA}）。"
