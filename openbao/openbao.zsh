# openbao.zsh — the homelab OpenBao (on the Tang Pi) from this shell.
#
# Points the `bao` CLI at the server, and adds bao-sync-user, which copies
# every secret under kv/user/<user>/ to local files, one value per file, for
# tools that read secrets from files (Ansible's sudo passwords, opencode's
# {file:...}, ...).
#
# Usage:
#   bao-sync-user [-d DIR] [-u USER] [-h]
#
#   -u USER   OpenBao userpass login and path, kv/user/USER/ (default: kdehairy).
#   -d DIR    Where to write (default: ~/.secrets).
#
# kv/user/USER/<secret> with key <key> becomes DIR/<secret>.<key> (mode 0600,
# DIR 0700), holding the bare value with no trailing newline. Non-string
# values are written as JSON.
#
# It logs in as you (userpass; asks for your password) only when there's no
# valid token yet, so nothing on this machine can read OpenBao on its own.
# Every value is read before any file changes; on an error nothing changes.
# Files an earlier run wrote whose secret or key is gone from OpenBao are
# deleted (tracked in DIR/.bao-sync-user-USER); other files in DIR are never
# touched. Sub-folders of kv/user/USER/, and names that aren't safe as file
# names, are skipped. Values are never printed: only the file names.

export BAO_ADDR=https://192.168.50.82:8200
export BAO_CACERT=${HOME}/homelab-secrets/openbao/tls.crt

_bao_sync_user_usage() {
  print -r -- 'usage: bao-sync-user [-d DIR] [-u USER] [-h]'
  print -r -- '  -u USER  userpass login and kv/user/USER/ path (default: kdehairy)'
  print -r -- '  -d DIR   output folder, one file per <secret>.<key> (default: ~/.secrets)'
}

bao-sync-user() {
  emulate -L zsh
  setopt pipe_fail extended_glob

  local user=kdehairy dir= opt OPTIND OPTARG
  while getopts 'd:u:h' opt; do
    case $opt in
      d) dir=$OPTARG ;;
      u) user=$OPTARG ;;
      h) _bao_sync_user_usage; return 0 ;;
      *) _bao_sync_user_usage >&2; return 2 ;;
    esac
  done
  dir=${dir:-$HOME/.secrets}

  local cmd
  for cmd in bao jq; do
    (( $+commands[$cmd] )) || { print -u2 -- "bao-sync-user: $cmd not found"; return 1 }
  done

  # Reuse the token from an earlier `bao login` while it's still valid.
  if ! bao token lookup >/dev/null 2>&1; then
    print -u2 -- "bao-sync-user: logging in to $BAO_ADDR as $user"
    bao login -no-print -method=userpass "username=$user" || return 1
  fi

  # An empty path makes `bao kv list` print `{}` and exit 2: that's 0 secrets.
  # Real errors (denied, sealed, unreachable) also exit 2, but print nothing.
  local listing rc
  listing=$(bao kv list -format=json "kv/user/$user")
  rc=$?
  if (( rc == 2 )) && [[ $listing == '{}' ]]; then
    listing='[]'
  elif (( rc != 0 )); then
    print -u2 -- "bao-sync-user: can't list kv/user/$user (bao exit $rc)"
    return 1
  fi
  local -a names
  names=( ${(f)"$(print -r -- $listing | jq -r '.[] | select(endswith("/") | not)')"} )

  # Safe as a file name: no `/`, no leading dot.
  local safe='[A-Za-z0-9_-][A-Za-z0-9_.-]#'
  local manifest=$dir/.bao-sync-user-$user stage= name key json f old_umask=$(umask)
  local -a keys files
  umask 077
  {
    mkdir -p -- $dir || return 1
    stage=$(mktemp -d -- "$dir/.bao-sync-user.XXXXXX") || return 1

    for name in $names; do
      if [[ $name != ${~safe} ]]; then
        print -u2 -- "bao-sync-user: skipping kv/user/$user/$name: not a safe file name"
        continue
      fi
      # Piped, not <<<: zsh here-strings go through a temp file.
      json=$(bao kv get -format=json "kv/user/$user/$name") || {
        print -u2 -- "bao-sync-user: can't read kv/user/$user/$name; nothing changed"
        return 1
      }
      keys=( ${(f)"$(print -r -- $json | jq -r '.data.data | keys[]')"} )
      for key in $keys; do
        if [[ $key != ${~safe} ]]; then
          print -u2 -- "bao-sync-user: skipping key $key of $name: not a safe file name"
          continue
        fi
        print -r -- $json \
          | jq -j --arg k $key '.data.data[$k] | if type == "string" then . else tojson end' \
          >$stage/$name.$key || return 1
        files+=( $name.$key )
      done
    done

    for f in $files; do
      mv -f -- $stage/$f $dir/$f || return 1
    done
    # Delete what an earlier run wrote that OpenBao no longer has.
    if [[ -r $manifest ]]; then
      for f in ${(f)"$(<$manifest)"}; do
        (( ${files[(Ie)$f]} )) || [[ $f != ${~safe} ]] || rm -f -- $dir/$f
      done
    fi
    print -rl -- $files >$manifest

    (( $#files )) && print -l -- ${files/#/  }
    print -- "bao-sync-user: ${#files} file(s) from kv/user/$user -> $dir"
  } always {
    umask $old_umask
    [[ -n $stage ]] && rm -rf -- $stage
  }
}
