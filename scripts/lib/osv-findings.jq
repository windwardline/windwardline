# Classify osv-scanner v2 --format=json output as fixable or unfixable.
#   jq -f scripts/lib/osv-findings.jq osv.json
# -> {"fixable":[{package,version,fixed,ids,lockfiles}],
#     "unfixable":[{package,version,ids,lockfiles}], "count":N}
#
# A vulnerability's fix is the lowest non-prerelease `fixed` event above the
# installed version, taken from a range of an `affected` entry for the same
# package and ecosystem that applies to the installed version. A package with
# any vulnerability lacking such a fix is unfixable. `fixed` for a fixable
# package is the highest of its vulnerabilities' fixes.

# Semver sort key: [major, minor, patch, ...] numerically; build metadata and
# prerelease tails are dropped (prerelease fixes never reach comparison).
def vkey:
  sub("\\+.*$"; "") | sub("-.*$"; "") | split(".")
  | map(tonumber? // 0) | . + [0, 0, 0, 0] | .[0:4];

def prerelease: sub("\\+.*$"; "") | contains("-");

# Intervals {from, to, kind} for one range's events, walked in order.
def intervals:
  reduce (.events // [])[] as $e ({open: null, out: []};
    if $e.introduced != null then .open = $e.introduced
    elif $e.fixed != null and .open != null then
      .out += [{from: .open, to: $e.fixed, kind: "fixed"}] | .open = null
    elif $e.last_affected != null and .open != null then
      .out += [{from: .open, to: $e.last_affected, kind: "last_affected"}] | .open = null
    else . end)
  | .out + (if .open != null then [{from: .open, to: null, kind: "open"}] else [] end)
  | .[];

# Lowest usable fix above $v for one vulnerability, or null.
def fix_for($name; $eco; $v):
  ($v | vkey) as $vk
  | [ (.affected // [])[]
      | select(.package.name == $name and .package.ecosystem == $eco)
      | (.ranges // [])[]
      | intervals
      | select(.kind == "fixed" and (.to | prerelease | not))
      | select((.from | vkey) <= $vk and $vk < (.to | vkey))
      | .to ]
  | sort_by(vkey) | first;

[ .results[]? as $r
  | ($r.source.path) as $path
  | $r.packages[]?
  | select((.vulnerabilities // []) | length > 0)
  | .package as $p
  | { package: $p.name, version: $p.version, ecosystem: $p.ecosystem, lockfile: $path,
      vulns: [ .vulnerabilities[]
               | { id, fix: fix_for($p.name; $p.ecosystem; $p.version) } ] } ]
| group_by([.package, .ecosystem, .version])
| map(
    { package: .[0].package,
      version: .[0].version,
      ids: ([.[].vulns[].id] | unique),
      lockfiles: ([.[].lockfile] | unique),
      fixes: [.[].vulns[].fix] } )
| sort_by([.package, (.version | vkey)])
| { fixable:   [ .[] | select(all(.fixes[]; . != null))
                | {package, version, fixed: (.fixes | sort_by(vkey) | last), ids, lockfiles} ],
    unfixable: [ .[] | select(any(.fixes[]; . == null))
                | {package, version, ids, lockfiles} ] }
| .count = (.fixable | length) + (.unfixable | length)
