#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGETS_DIR="${ROOT_DIR}/targets"
MODULES_DIR="${ROOT_DIR}/modules"
FILES_DIR="${ROOT_DIR}/files"
OUTPUT_ROOT="${ROOT_DIR}/output"
CACHE_ROOT="${ROOT_DIR}/cache/dl"

DRY_RUN=0
INSPECT=0
FORCE_PULL=0
CLI_MODULES_SET=0
CLI_MODULES=""
CLI_HOSTNAME=""
CLI_LAN_IP=""
CLI_ROOTFS_PARTSIZE=""
CLI_MIRROR=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [options] <target|all>

Options:
  --list                     List available targets
  --modules                  List available modules
  --inspect                  Render module files & uci-defaults and print them without running Docker
  --dry-run                  Print resolved build config and docker command without running
  --pull                     Pull the latest official ImageBuilder Docker image before building
  --override-modules <list>  Override module list (space-separated) for this run
  --hostname <name>          Override HOSTNAME for this run
  --lan-ip <ip>              Override LAN_IP for this run
  --rootfs-partsize <mb>     Override ROOTFS_PARTSIZE (MB) for this run
  --mirror <url>             Override IMMORTALWRT_MIRROR for this run
  -h, --help                 Show this help message

Examples:
  $(basename "$0") --list
  $(basename "$0") --modules
  $(basename "$0") --inspect r4s
  $(basename "$0") x86_64
  $(basename "$0") all
EOF
}

list_targets() {
  local f
  for f in "${TARGETS_DIR}"/*.env; do
    [ -e "$f" ] || continue
    basename "$f" .env
  done
}

list_modules() {
  local d
  for d in "${MODULES_DIR}"/*/; do
    [ -d "$d" ] || continue
    basename "$d"
  done
}

# 读取包列表文件，忽略空行和 # 注释
read_package_file() {
  local file="$1"
  [ -f "$file" ] || return 0
  sed -e 's/#.*$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$file" | awk 'NF { print $0 }'
}

# 提取 .env 文件中声明的变量名，构造 envsubst 白名单，避免误替换脚本内普通 shell 变量
collect_env_vars() {
  local file
  for file in "$@"; do
    [ -f "$file" ] || continue
    sed -nE 's/^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=.*/$\1/p' "$file"
  done | sort -u | tr '\n' ' '
}

render_template() {
  local src="$1"
  local dst="$2"
  local subst_vars="$3"
  mkdir -p "$(dirname "$dst")"
  envsubst "$subst_vars" < "$src" > "$dst"
}

# 复制目录到暂存区：.tmpl 后缀文件自动渲染模板并去掉 .tmpl 后缀，其余文件原样复制
copy_files_tree() {
  local src_root="$1"
  local dst_root="$2"
  local subst_vars="$3"
  [ -d "$src_root" ] || return 0

  local src_file rel_path dst_file
  while IFS= read -r -d '' src_file; do
    rel_path="${src_file#"${src_root}/"}"
    [ "$(basename "$rel_path")" = ".gitkeep" ] && continue

    if [[ "$rel_path" == *.tmpl ]]; then
      dst_file="${dst_root}/${rel_path%.tmpl}"
      render_template "$src_file" "$dst_file" "$subst_vars"
      chmod --reference="$src_file" "$dst_file" 2>/dev/null || true
    else
      dst_file="${dst_root}/${rel_path}"
      mkdir -p "$(dirname "$dst_file")"
      cp -a "$src_file" "$dst_file"
    fi
  done < <(find "$src_root" -type f -print0)
}

build_target() {
  local target="$1"
  local target_env="${TARGETS_DIR}/${target}.env"
  local secrets_env="${ROOT_DIR}/secrets.env"

  if [ ! -f "$target_env" ]; then
    echo "Error: unknown target '${target}'. Available targets:" >&2
    list_targets >&2
    return 1
  fi

  if ! command -v envsubst >/dev/null 2>&1; then
    echo "Error: envsubst is required (install gettext-base)." >&2
    return 1
  fi

  # 在子 shell 中加载配置，避免不同目标之间的变量互相污染
  (
    local -a env_files=()
    # 先加载 secrets.env.example 作为安全默认值，再依次覆盖 version.env -> secrets.env -> target.env
    [ -f "${ROOT_DIR}/secrets.env.example" ] && env_files+=("${ROOT_DIR}/secrets.env.example")
    env_files+=("${ROOT_DIR}/version.env")
    [ -f "$secrets_env" ] && env_files+=("$secrets_env")
    env_files+=("$target_env")

    MODULES=""
    EXTRA_MODULES=""
    EXTRA_PACKAGES=""

    set -a
    local f
    for f in "${env_files[@]}"; do
      # shellcheck source=/dev/null
      source "$f"
    done
    # 命令行显式覆盖参数拥有最高优先级（供 CLI / 本地 Web UI 按次指定）
    [ "$CLI_MODULES_SET" -eq 1 ] && MODULES="$CLI_MODULES"
    [ -n "$CLI_HOSTNAME" ] && HOSTNAME="$CLI_HOSTNAME"
    [ -n "$CLI_LAN_IP" ] && LAN_IP="$CLI_LAN_IP"
    [ -n "$CLI_ROOTFS_PARTSIZE" ] && ROOTFS_PARTSIZE="$CLI_ROOTFS_PARTSIZE"
    [ -n "$CLI_MIRROR" ] && IMMORTALWRT_MIRROR="$CLI_MIRROR"
    set +a

    local subst_vars
    subst_vars="$(collect_env_vars "${env_files[@]}")"

    # 计算最终模块列表（MODULES 优先，否则 DEFAULT_MODULES + EXTRA_MODULES），保序去重
    local raw_modules
    if [ "$CLI_MODULES_SET" -eq 1 ] || [ -n "${MODULES:-}" ]; then
      raw_modules="${MODULES}"
    else
      raw_modules="${DEFAULT_MODULES:-} ${EXTRA_MODULES:-}"
    fi

    local -a resolved_modules=()
    local -A seen_modules=()
    local mod
    for mod in $raw_modules; do
      if [ -z "${seen_modules[$mod]+x}" ]; then
        if [ ! -d "${MODULES_DIR}/${mod}" ]; then
          echo "Error: unknown module '${mod}' referenced by target '${target}'." >&2
          echo "Available modules:" >&2
          list_modules >&2
          return 1
        fi
        seen_modules["$mod"]=1
        resolved_modules+=("$mod")
      fi
    done

    local staging_files
    staging_files="$(mktemp -d)"
    trap 'rm -rf "$staging_files"' EXIT

    local -a pkg_list=()
    local idx=0
    for mod in "${resolved_modules[@]}"; do
      local mod_dir="${MODULES_DIR}/${mod}"
      if [ -f "${mod_dir}/packages.txt" ]; then
        local line
        while IFS= read -r line; do
          [ -n "$line" ] && pkg_list+=("$line")
        done < <(read_package_file "${mod_dir}/packages.txt")
      fi

      copy_files_tree "${mod_dir}/files" "$staging_files" "$subst_vars"

      if [ -f "${mod_dir}/uci-defaults.sh" ]; then
        idx=$((idx + 1))
        local uci_dst
        # 使用 99-z 前缀，确保在 ImmortalWrt 自带的 99-default-settings* 之后执行
        uci_dst="$(printf '%s/etc/uci-defaults/99-z%02d-%s' "$staging_files" "$idx" "$mod")"
        render_template "${mod_dir}/uci-defaults.sh" "$uci_dst" "$subst_vars"
        chmod 0755 "$uci_dst"
      fi
    done

    # 额外静态文件覆盖层：files/common -> files/<target>
    copy_files_tree "${FILES_DIR}/common" "$staging_files" "$subst_vars"
    copy_files_tree "${FILES_DIR}/${target}" "$staging_files" "$subst_vars"

    if [ -n "${EXTRA_PACKAGES:-}" ]; then
      local extra_pkg
      for extra_pkg in $EXTRA_PACKAGES; do
        pkg_list+=("$extra_pkg")
      done
    fi

    local packages=""
    if [ "${#pkg_list[@]}" -gt 0 ]; then
      packages="${pkg_list[*]}"
    fi

    local has_custom_files=0
    if [ -n "$(find "$staging_files" -mindepth 1 -print -quit)" ]; then
      has_custom_files=1
    fi

    local image="immortalwrt/imagebuilder:${TARGET_TAG}-${IMMORTALWRT_VERSION}"
    local out_dir="${OUTPUT_ROOT}/${target}"
    local dl_dir="${CACHE_ROOT}/${TARGET_TAG}-${IMMORTALWRT_VERSION}"

    echo "=========================================="
    echo "Target:   ${target}"
    echo "Image:    ${image}"
    echo "Profile:  ${PROFILE}"
    echo "Modules:  ${resolved_modules[*]:-<none>}"
    echo "Packages: ${packages:-<official defaults>}"
    echo "Output:   ${out_dir}"
    [ -n "${HOSTNAME:-}" ] && echo "Hostname: ${HOSTNAME}"
    [ -n "${LAN_IP:-}" ] && echo "LAN IP:   ${LAN_IP}"
    [ -n "${ROOTFS_PARTSIZE:-}" ] && echo "RootFS:   ${ROOTFS_PARTSIZE} MB"
    [ -n "${IMMORTALWRT_MIRROR:-}" ] && echo "Mirror:   ${IMMORTALWRT_MIRROR}"
    echo "=========================================="

    if [ "$INSPECT" -eq 1 ]; then
      echo ""
      echo "Rendered files to be embedded into firmware (/):"
      if [ "$has_custom_files" -eq 0 ]; then
        echo "  (none)"
      else
        local rf
        while IFS= read -r rf; do
          local rel="${rf#"${staging_files}"}"
          echo ""
          echo "--- ${rel} ---"
          cat "$rf"
        done < <(find "$staging_files" -type f | sort)
      fi
      return 0
    fi

    local -a docker_args=(
      --rm
      -v "${out_dir}:/output"
      -v "${dl_dir}:/home/build/immortalwrt/dl"
      -e "PROFILE=${PROFILE}"
      -e "PACKAGES=${packages}"
      -e "EXTRA_IMAGE_NAME=${EXTRA_IMAGE_NAME:-}"
      -e "ROOTFS_PARTSIZE=${ROOTFS_PARTSIZE:-}"
      -e "DISABLED_SERVICES=${DISABLED_SERVICES:-}"
      -e "IMMORTALWRT_MIRROR=${IMMORTALWRT_MIRROR:-}"
    )

    if [ "$has_custom_files" -eq 1 ]; then
      # mktemp -d 默认权限为 0700，放开读与目录遍历权限以兼容容器内非 root / userns-remap 用户
      chmod -R a+rX "$staging_files"
      docker_args+=(-v "${staging_files}:/custom-files:ro")
    fi

    local proxy_var
    for proxy_var in http_proxy https_proxy all_proxy no_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY; do
      if [ -n "${!proxy_var:-}" ]; then
        docker_args+=(-e "${proxy_var}=${!proxy_var}")
      fi
    done

    local container_cmd='
set -euo pipefail
if [ -n "${IMMORTALWRT_MIRROR:-}" ]; then
  sed -i "s|https://downloads.immortalwrt.org|${IMMORTALWRT_MIRROR%/}|g" repositories.conf
fi
args=(
  "PROFILE=${PROFILE}"
  "BIN_DIR=/output"
)
[ -n "${PACKAGES:-}" ] && args+=("PACKAGES=${PACKAGES}")
[ -n "${EXTRA_IMAGE_NAME:-}" ] && args+=("EXTRA_IMAGE_NAME=${EXTRA_IMAGE_NAME}")
[ -n "${ROOTFS_PARTSIZE:-}" ] && args+=("ROOTFS_PARTSIZE=${ROOTFS_PARTSIZE}")
[ -n "${DISABLED_SERVICES:-}" ] && args+=("DISABLED_SERVICES=${DISABLED_SERVICES}")
[ -d "/custom-files" ] && args+=("FILES=/custom-files")
exec make image "${args[@]}"
'

    if [ "$DRY_RUN" -eq 1 ]; then
      echo "[dry-run] docker run ${docker_args[*]} ${image} bash -c '<make image>'"
      return 0
    fi

    if ! command -v docker >/dev/null 2>&1; then
      echo "Error: docker is not installed or not in PATH." >&2
      return 1
    fi

    mkdir -p "$out_dir" "$dl_dir"
    # 兼容 rootless / userns-remap Docker：确保容器内非 root 用户对挂载的输出与缓存目录可写
    chmod 0777 "$out_dir" "$dl_dir"

    if [ "$FORCE_PULL" -eq 1 ]; then
      docker pull "$image"
    fi

    docker run "${docker_args[@]}" "$image" bash -c "$container_cmd"

    echo ""
    echo "Build completed for '${target}'. Output files:"
    ls -lh "$out_dir"
  )
}

main() {
  local target=""

  while [ $# -gt 0 ]; do
    case "$1" in
      --list)
        list_targets
        exit 0
        ;;
      --modules)
        list_modules
        exit 0
        ;;
      --inspect)
        INSPECT=1
        shift
        ;;
      --dry-run)
        DRY_RUN=1
        shift
        ;;
      --pull)
        FORCE_PULL=1
        shift
        ;;
      --override-modules)
        if [ $# -lt 2 ]; then
          echo "Error: --override-modules requires a value" >&2
          exit 1
        fi
        CLI_MODULES_SET=1
        CLI_MODULES="$2"
        shift 2
        ;;
      --hostname)
        CLI_HOSTNAME="${2:?--hostname requires a value}"
        shift 2
        ;;
      --lan-ip)
        CLI_LAN_IP="${2:?--lan-ip requires a value}"
        shift 2
        ;;
      --rootfs-partsize)
        CLI_ROOTFS_PARTSIZE="${2:?--rootfs-partsize requires a value}"
        shift 2
        ;;
      --mirror)
        CLI_MIRROR="${2:?--mirror requires a value}"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      -*)
        echo "Error: unknown option '$1'" >&2
        usage >&2
        exit 1
        ;;
      *)
        if [ -n "$target" ]; then
          echo "Error: only one target or 'all' may be specified." >&2
          usage >&2
          exit 1
        fi
        target="$1"
        shift
        ;;
    esac
  done

  if [ -z "$target" ]; then
    usage >&2
    exit 1
  fi

  if [ "$target" = "all" ]; then
    local t
    for t in $(list_targets); do
      build_target "$t"
    done
  else
    build_target "$target"
  fi
}

main "$@"
