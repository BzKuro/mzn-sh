# shellcheck shell=bash
# Built into the entry point. In particular, updating an older cached installation
# must not introduce an extra download on the first offline menu invocation.
ui_full=0
ui_active=0
ui_dirty=0
declare -A ui_last=()

ui_size() {
    local dims
    dims=$(stty size 2>/dev/null) || return 1
    read -r ui_height ui_width <<< "$dims"
    [[ $ui_height =~ ^[1-9][0-9]{0,4}$ && $ui_width =~ ^[1-9][0-9]{0,4}$ ]] || return 1
    (( ui_height >= 9 && ui_width >= 30 ))
}

ui_init() {
    local sample=中
    [[ -t 0 ]] || die '交互菜单需要终端，请在 SSH 中分配 TTY 或使用命令行参数。'
    ui_full=0
    [[ ${MZN_PLAIN:-0} != 1 && -t 1 && ${TERM:-dumb} != dumb ]] || return 0
    ui_size || return 0
    # A byte-oriented shell cannot safely truncate Chinese text.
    if (( ${#sample} != 1 )); then
        if (export LC_ALL=C.UTF-8; (( ${#sample} == 1 ))) 2>/dev/null; then
            export LC_ALL=C.UTF-8
        else
            return 0
        fi
    fi
    ui_full=1
    ui_reset=$'\033[0m'
    ui_title=$'\033[1;36m'
    ui_select=$'\033[1;30;106m'
    ui_muted=$'\033[2m'
    ui_good=$'\033[32m'
    ui_bad=$'\033[33m'
    if [[ -n ${NO_COLOR:-} ]]; then
        ui_title=$'\033[1m'; ui_select=$'\033[7m'; ui_muted=; ui_good=; ui_bad=
    fi
    trap 'ui_dirty=1' WINCH
    trap 'exit 129' HUP
}

ui_leave() {
    if (( ui_active )); then
        ui_active=0
        printf '\033[0m\033[?25h\033[?1049l'
    fi
}

# Keep verbose commands, paste and free-text input on the normal terminal.
# Returning to the menu preserves the output in terminal scrollback.
ui_output() {
    if (( ui_full )); then
        ui_leave
        printf '\n%s  MZN   /   %s%s\n\n' "$ui_title" "$1" "$ui_reset"
    fi
}

ui_pause() {
    local unused
    if (( ui_full )); then
        printf '\n%s  按 Enter 返回菜单%s ' "$ui_title" "$ui_reset"
        IFS= read -r unused || exit 0
    fi
}

ui_message() {
    ui_output '提示'
    warn "$1"
    ui_pause
}

ui_run() {
    local label=$1
    shift
    if [[ $1 == --relay && $# == 1 ]]; then ui_leave; else ui_output "$label"; fi
    if ! /bin/bash -- "$0" "$@"; then
        warn '操作未完成，请检查上方提示。'
    elif [[ $1 == --relay && $# == 1 ]]; then
        return 0
    fi
    ui_pause
}

# Set ui_text and ui_len. Bound work even for long names and pasted tags.
# Menu glyphs are ASCII or Chinese. Use a conservative width for other Unicode.
ui_fit() {
    local s=${1:0:$2} limit=$2 i ch width cut=0 cut_width=0
    s=${s//[[:cntrl:]]/ }
    ui_text=; ui_len=0
    for (( i=0; i<${#s}; i++ )); do
        ch=${s:i:1}
        if [[ $ch == [\ -~] ]]; then width=1; else width=2; fi
        if (( ui_len + width > limit )); then break; fi
        ui_text+=$ch; ui_len=$((ui_len+width))
        if (( ui_len <= limit-2 )); then cut=$((i+1)); cut_width=$ui_len; fi
    done
    if (( i < ${#1} && limit >= 2 )); then
        ui_text="${ui_text:0:cut}.."; ui_len=$((cut_width+2))
    fi
}

ui_pad() {
    local fill
    printf -v fill '%*s' "$(($1-ui_len))" ''
    ui_text+=$fill
}

# One frame per keypress. No external commands in the navigation loop.
ui_draw() {
    local width=$((ui_width-1)) x y n i item tone frame='' row line value left
    local hint pos count=${#keys[@]} h=${#ui_info[@]} tail="v$MZN_VERSION  "
    (( width <= 96 )) || width=96
    x=$(((ui_width-width)/2+1))
    if (( ! ui_active )); then
        ui_active=1
        frame+=$'\033[?1049h\033[?25l'
    fi
    if (( ui_dirty )); then frame+=$'\033[2J'; ui_dirty=0; fi
    ui_fit "  MZN  /  $title" "$((width-${#tail}))"; ui_pad "$((width-${#tail}))"
    frame+=$'\033['"1;${x}H$ui_title$ui_text$tail$ui_reset"
    # Preserve at least three selectable lines on very short phone screens.
    (( h <= ui_height-7 )) || h=$((ui_height-7))
    for ((i=0; i<h; i++)); do
        item=${ui_info[i]}; tone=
        case "$item" in
            *未运行*|*已停止*|*未安装*|*异常*|*未检测*|*未识别*|*失败*|*无法*|*断开*) tone=$ui_bad ;;
            *运行中*|*已监听*|*已启用*) tone=$ui_good ;;
        esac
        ui_fit "  $item" "$width"
        frame+=$'\033['"$((i+2));${x}H$tone$ui_text$ui_reset"
    done
    y=$((h+2))
    printf -v line '%*s' "$((width-4))" ''
    line=${line// /─}
    frame+=$'\033['"$y;${x}H$ui_muted  $line$ui_reset"
    space=$((ui_height-y-2))
    (( space <= count )) || space=$count
    if (( index < offset )); then offset=$index; fi
    if (( index >= offset+space )); then offset=$((index-space+1)); fi
    if (( offset > count-space )); then offset=$((count-space)); fi
    for (( i=offset; i<offset+space; i++ )); do
        y=$((y+1))
        printf -v row ' %s %2s  ' ' ' "${keys[i]^^}"
        tone=
        if (( i == index )); then
            tone=$ui_select; row=" >${row:2}"
        elif [[ ${names[i]} == *卸载* || ${names[i]} == *删除* ]]; then
            tone=$ui_bad
        fi
        ui_fit "$row${names[i]}" "$((width-1))"
        left=$ui_len; row=$ui_text
        value=${values[i]}
        if [[ -n $value ]] && (( width-left >= 8 )); then
            ui_fit "$value" "$((width-left-4))"
            printf -v hint '%*s%s  ' "$((width-left-ui_len-2))" '' "$ui_text"
            if (( i != index )); then hint="$ui_muted$hint"; fi
            row+=$hint
        else
            ui_text=$row; ui_pad "$width"; row=$ui_text
        fi
        frame+=$'\033['"$y;${x}H$tone$row$ui_reset"
    done
    pos="$((index+1))/$count  "
    if [[ -n $digits ]]; then pos="[$digits]  "; fi
    if [[ -n $error ]]; then
        hint=$error
    elif (( width >= 59 )); then
        hint="↑↓ 选择   Enter 确认   Esc $back   编号跳转"
        if [[ $refresh == yes && $width -ge 68 ]]; then hint+="   F 刷新"; fi
    elif (( width >= 37 )); then
        hint="↑↓ 选择  Enter 确认  0 $back"
    else
        hint="↑↓  Enter  0 $back"
    fi
    ui_fit "  $hint" "$((width-${#pos}))"
    frame+=$'\033['"$((ui_height-1));${x}H$ui_muted  $line$ui_reset"
    frame+=$'\033['"$ui_height;${x}H"$'\033[K'"$ui_title$ui_text"$'\033['"$ui_height;$((x+width-${#pos}))H$pos$ui_reset"
    printf '%s' "$frame"
}

ui_key() {
    local c code='' rc
    key=
    if IFS= read -rsn1 -t 1 c; then
        key=${c:-enter}
    else
        rc=$?
        if (( rc <= 128 )); then exit 0; fi
        return 0
    fi
    [[ $key == $'\033' ]] || return 0
    if ! IFS= read -rsn1 -t 0.18 c; then key=back; return 0; fi
    key=ignore
    [[ $c == '[' || $c == O ]] || return 0
    while (( ${#code} < 16 )) && IFS= read -rsn1 -t 0.18 c; do
        code+=$c
        [[ $c == [0-9\;] ]] || break
    done
    case "$code" in
        A) key=up ;; B) key=down ;; C) key=enter ;; D) key=back ;;
        H|1~|7~) key=home ;; F|4~|8~) key=end ;;
        5~) key=pgup ;; 6~) key=pgdown ;;
    esac
}

# Caller provides ui_info[] and "key|action|value" arguments. Return by
# variable so the cursor state survives nested menus without a subshell.
ui_menu() {
    local id=$1 title=$2 back=$3 refresh=no
    shift 3
    local -a keys=() names=() values=()
    local index=0 offset=0 space=1 digits='' error='' k name val key i count=$# hit
    local ui_text ui_len
    case "$id" in setup|node|relay|relay_setup|switches) refresh=yes ;; esac
    for i in "$@"; do
        IFS='|' read -r k name val <<< "$i"
        if [[ $id != confirm && ${ui_last[$id]:-} == "$k" ]]; then index=${#keys[@]}; fi
        keys+=("$k"); names+=("$name"); values+=("$val")
    done
    ui_dirty=1
    while (( ui_full )); do
        if (( ui_dirty )) && ! ui_size; then ui_leave; ui_full=0; break; fi
        ui_draw
        while :; do
            ui_key
            if [[ -n $key ]] || (( ui_dirty )); then break; fi
        done
        error=
        case "$key" in
            '') continue ;;
            back|q|Q|$'\004') ui_choice=0; return 0 ;;
            enter|$'\r')
                if [[ $digits == 0 ]]; then ui_choice=0; return 0; fi
                if [[ -n $digits && $digits != "${keys[index]}" ]]; then
                    error='编号无效'; digits=; continue
                fi
                ui_choice=${keys[index]}
                ui_last[$id]=$ui_choice
                return 0 ;;
            up|k) index=$(((index+count-1)%count)) ;;
            down|j) index=$(((index+1)%count)) ;;
            home) index=0 ;;
            end) index=$((count-1)) ;;
            pgup) index=$((index>space ? index-space : 0)) ;;
            pgdown) index=$((index+space<count ? index+space : count-1)) ;;
            f|F) if [[ $refresh == yes ]]; then ui_choice=f; return 0; fi ;;
            $'\177'|$'\b') digits=; continue ;;
            [0-9a-zA-Z])
                if [[ $key == [0-9] && $digits == [1-9]* && ${#digits} -lt 5 ]]; then
                    digits+=$key
                else
                    digits=${key,,}
                fi
                if [[ $digits == 0 ]]; then error="Enter $back"; continue; fi
                hit=no
                for ((i=0; i<count; i++)); do
                    if [[ ${keys[i]} == "$digits" ]]; then index=$i; hit=yes; break; fi
                done
                if [[ $hit != yes ]]; then error='编号无效'; fi
                continue ;;
            *) continue ;;
        esac
        digits=
    done
    printf '\n  %s\n' "$title"
    for i in "${ui_info[@]}"; do printf '  %s\n' "$i"; done
    for ((i=0; i<count; i++)); do
        printf '  %2s  %s  %s\n' "${keys[i]^^}" "${names[i]}" "${values[i]}"
    done
    printf '   0  %s\n选择操作：' "$back"
    IFS= read -r ui_choice || exit 0
    ui_choice=${ui_choice,,}
    if [[ $ui_choice == q || -z $ui_choice ]]; then ui_choice=0; fi
}

ui_confirm() {
    local -a ui_info=("$1")
    if [[ -n ${2:-} ]]; then ui_info+=("$2"); fi
    # The complete target of a potentially destructive operation must be visible.
    local ui_text ui_len
    if (( ui_full )); then ui_fit "$1" "$((ui_width-3))"; fi
    if (( ui_full )) && [[ $ui_text == "$1" ]]; then
        ui_menu confirm '操作确认' '取消' 'n|取消|默认' 'y|确认执行'
        [[ $ui_choice == y ]]
    else
        ui_leave
        printf '%s ' "${ui_info[@]}"
        printf '[y/N]：'
        IFS= read -r ui_choice || exit 0
        [[ $ui_choice == [Yy] ]]
    fi
}
