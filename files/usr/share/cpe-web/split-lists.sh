#!/bin/sh
# Called by the two scheduled jobs and the authenticated split configuration API.
set -eu
umask 077
kind=$1
dns=/etc/smartdns
scripts=/root/script
main=$dns/address.conf
white=$dns/conf.d/domain-white.list
edits=$dns/.cpe-mainland-edits
routes=$scripts/chnroute-ipset
fail() { echo "$*" >&2; exit 1; }
progress() { printf 'progress %s\n' "$1"; }

# Keep the small suffix index in memory, not the mainland database. Preserve
# shadowed entries as comments so later removals can reactivate them.
guard_white() {
    awk -F/ '
        FILENAME==ARGV[1] {
            sub(/^# cpe-local /,"")
            row[++n]=$0
            if ($1!="nameserver " || $3!="oversea") next
            p=tolower($2)
            while (p!="") { wanted[p]=1; if (!sub(/^[^.]+\./,"",p)) break }
            next
        }
        $1=="nameserver " && $3=="china" && (tolower($2) in wanted) { localname[tolower($2)]=1 }
        END {
            for (i=1;i<=n;i++) {
                split(row[i],a,"/"); p=tolower(a[2]); prefix=""
                while (p!="" && a[1]=="nameserver ") {
                    if (p in localname) { prefix="# cpe-local "; break }
                    if (!sub(/^[^.]+\./,"",p)) break
                }
                print prefix row[i]
            }
        }' "$1" "$2"
}
case "$kind" in
    reload)
        # Never warm the new policy from the previous policy's saved answers.
        # The next stop will populate the normal cache again.
        cache=$dns/smartdns.cache
        configured=$(uci -q get 'smartdns.@smartdns[0].cache_file' || :)
        case "$configured" in ''|"$cache") ;; *) fail "custom cache path; verify before applying";; esac
        /etc/init.d/smartdns stop
        if [ -f "$cache" ]; then
            mv "$cache" "$cache.prev" || { /etc/init.d/smartdns start; exit 1; }
        fi
        /etc/init.d/smartdns start
        sleep 1
        /etc/init.d/smartdns running
        exit ;;
    guard) guard_white "$2" "$3"; exit ;;
    search)
        query=$2; page=$3
        case "$query" in *[!a-zA-Z0-9._-]*) exit 1;; esac
        case "$page" in ''|*[!0-9]*|??????*) exit 1;; esac
        [ "${#query}" -le 253 ] && [ -f "$main" ] || exit 1
        LC_ALL=C grep -iF -e "$query" "$main" | awk -F/ -v q="$query" -v page="$page" '
          BEGIN { q=tolower(q); printf "{\"status\":\"ok\",\"items\":[" }
          $1=="nameserver " && $3=="china" && $2~/^[a-zA-Z0-9._-]+$/ && (!q || index(tolower($2),q)) {
              if (++n<=page*40) next
              if (++shown>40) exit
              printf "%s\"%s\"",(shown>1?",":""),$2
          }
          END { printf "],\"more\":%s}\n",(shown>40?"true":"false") }'
        exit ;;
    counts)
        for k in dns ip; do
            if [ "$k" = dns ]; then file=$main; else file=$routes; fi
            count=0
            if [ -s "$scripts/.cpe-$k.count" ]; then read -r count < "$scripts/.cpe-$k.count"
            elif [ -f "$file" ]; then count=$(wc -l < "$file"); fi
            printf '%s\n' "$count"
        done
        exit ;;
    dns|ip|add|remove) ;;
    *) exit 1 ;;
esac

if [ "${CPE_SPLIT_LOCKED:-}" != 1 ]; then
    mkdir -p /var/lock
    exec 8>/var/lock/cpe-split.lock
    flock -n 8 || fail "another update is in progress"
fi
tmp=$(mktemp -d /tmp/cpe-feed.XXXXXX)
pool=''
cleanup() {
    if [ -n "$pool" ]; then ipset destroy "$pool" 2>/dev/null || :; fi
    rm -f "$main.new.$$" "$routes.new.$$" "$edits.new.$$" "$white.new.$$" "$scripts/.cpe-$kind.count.new.$$"
    rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
fetch() {
    progress 12
    curl -q -fsSL --proto '=https' --connect-timeout 10 --max-time 120 --max-filesize 12582912 \
        -o "$tmp/feed" "https://raw.githubusercontent.com/$1"
    [ -s "$tmp/feed" ] || fail "empty feed"
    progress 45
}
validate_count() {
    count=$(wc -l < "$1")
    old=0
    if [ -s "$2" ]; then old=$(wc -l < "$2"); fi
    [ "$count" -ge "$3" ] && [ "$((count * 4))" -ge "$((old * 3))" ] || fail "unexpectedly short list"
    printf '%s\n' "$count" > "$scripts/.cpe-$kind.count.new.$$"
    progress 70
}
complete() {
    mv "$scripts/.cpe-$kind.count.new.$$" "$scripts/.cpe-$kind.count"
    printf 'count %s\n' "$count"
    logger -t cpe-split "$kind: $count entries" || :
}
if [ "$kind" = ip ]; then
    fetch metowolf/iplist/master/data/special/china.txt
    wan=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if ($i=="dev"){print $(i+1); exit}}')
    addr=''
    if [ -n "$wan" ]; then
        addr=$(ip -4 -o addr show dev "$wan" scope global | awk 'NR==1{split($4,a,"/"); print a[1]}')
    fi
    awk -v wan="$addr" '
      function add(s, a,n,i) {
          n=split(s,a,/[.\/]/)
          if (n!=5 || a[5]!~/^[0-9]+$/ || a[5]<1 || a[5]>32) exit 1
          for(i=1;i<=4;i++) if(a[i]!~/^[0-9]+$/ || a[i]>255) exit 1
          if (!seen[s]++) print "add chnroute " s
      }
      {sub(/\r$/,"")}
      !/^[ \t]*(#|$)/ {add($0)}
      END {
          add("10.0.0.0/8"); add("172.16.0.0/12"); add("192.168.0.0/16"); add("100.64.0.0/10"); add("119.29.29.29/32")
          split(wan,b,".")
          if(wan && b[1]!=10 && !(b[1]==172 && b[2]>=16 && b[2]<32) && !(b[1]==192 && b[2]==168) &&
             !(b[1]==100 && b[2]>=64 && b[2]<128)) add(wan "/32")
      }' "$tmp/feed" > "$tmp/routes"
    validate_count "$tmp/routes" "$routes" 1000
    ipset list chnroute -t | grep -q '^Type: hash:net$' || fail "missing routing set"
    ipset create "cpe_stage_$$" hash:net family inet hashsize 2048 maxelem 65536
    pool=cpe_stage_$$
    sed "s/^add chnroute /add $pool /" "$tmp/routes" > "$tmp/restore"
    ipset restore -f "$tmp/restore"
    [ "$(ipset list "$pool" -t | awk '/^Number of entries:/{print $4}')" = "$count" ] || fail "incomplete set"
    cp "$tmp/routes" "$routes.new.$$"
    if [ -f "$routes" ]; then cp -p "$routes" "$routes.prev"; fi
    progress 90
    ipset swap "$pool" chnroute
    if ! mv "$routes.new.$$" "$routes"; then ipset swap "$pool" chnroute; exit 1; fi
    complete
    exit
fi

[ -z "$(uci changes smartdns)" ] || fail "uncommitted resolver settings"
[ -f "$main" ] || fail "missing mainland list"
delta=/dev/null
if [ -f "$edits" ]; then delta=$edits; fi
if [ "$kind" = dns ]; then
    fetch felixonmars/dnsmasq-china-list/master/accelerated-domains.china.conf
    # The upstream list is sorted and unique. Only index the small user override file.
    awk -F/ '
      FILENAME==ARGV[1] {split($0,a," "); override[a[2]]=a[1]; next}
      function emit(d) {
          if (d !~ /^[a-z0-9_][a-z0-9_.-]*$/ || length(d)>253 || index(d,"..")) exit 1
          if (override[d]!="-" && prev!=d) print "nameserver /" d "/china"
          prev=d
          if (d in override) delete override[d]
          if (d=="ztna-dingtalk.com" || d=="lydaas.com") fixed[d]=1
      }
      /^[ \t]*(#|$)/ {next}
      $1!="server=" || NF!=3 || $3!~/^[0-9.]+\r?$/ {exit 1}
      { emit(tolower($2)) }
      END {
          if (!fixed["ztna-dingtalk.com"]) emit("ztna-dingtalk.com")
          if (!fixed["lydaas.com"]) emit("lydaas.com")
          for (d in override) if (override[d]=="+") print "nameserver /" d "/china"
      }' "$delta" "$tmp/feed" > "$tmp/main"
    validate_count "$tmp/main" "$main" 10000
else
    domain=$(printf '%s' "$2" | tr A-Z a-z)
    [ "${#domain}" -le 253 ] && printf '%s\n' "$domain" |
        awk -F. 'NF<2 || NR>1 {exit 1} {for(i=1;i<=NF;i++) if(length($i)>63 || $i!~/^[a-z0-9]([a-z0-9-]*[a-z0-9])?$/) exit 1}' || exit 1
    awk -F/ -v d="$domain" -v op="$kind" '
        $1=="nameserver " && tolower($2)==d && $3=="china" { found=1; if(op=="remove") next }
        {print}
        END {
            if(op=="add" && !found) print "nameserver /" d "/china"
            if ((op=="add" && found) || (op=="remove" && !found)) exit 1
        }' "$main" > "$tmp/main"
    awk -v d="$domain" -v op="$kind" '$2!=d; END{print (op=="add"?"+":"-"),d}' "$delta" > "$edits.new.$$"
fi

if [ -s "$white" ]; then guard_white "$white" "$tmp/main" > "$tmp/white"; fi
progress 85
# Publish on the destination filesystem. Roll back every changed file as a unit.
changed=''
publish() {
    if [ -e "$1" ]; then
        cmp -s "$1" "$2" && return 0
        cp -p "$1" "$1.prev" || return 1
    else
        : > "$1.prev" || return 1
    fi
    if [ "$2" != "$1.new.$$" ]; then cp "$2" "$1.new.$$" || return 1; fi
    mv "$1.new.$$" "$1" || return 1
    changed="$1 $changed"
}
apply_dns() {
    publish "$main" "$tmp/main" || return 1
    if [ -e "$tmp/white" ]; then publish "$white" "$tmp/white" || return 1; fi
    if [ -e "$edits.new.$$" ]; then publish "$edits" "$edits.new.$$" || return 1; fi
    [ -z "$changed" ] || sh "$0" reload
}
if ! apply_dns; then
    for file in $changed; do mv "$file.prev" "$file"; done
    /etc/init.d/smartdns restart || :
    fail "resolver update rolled back"
fi
if [ "$kind" = dns ]; then complete; fi
