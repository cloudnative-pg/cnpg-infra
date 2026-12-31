#!/usr/bin/env ruby
# frozen_string_literal: true
#
# Static validation of this repo's hand-maintained and generated YAML
# policy files -- no GitHub API calls, no credentials needed, safe to run
# in CI (see README's "Philosophy: laptop, not CI" -- anything that reads
# or writes live GitHub state stays laptop-only; this script only ever
# reads files already checked into the repo).
#
# Checks:
#   1. Every YAML file parses.
#   2. Every repo in generated/managed-repos.yaml has an entry in
#      repo-tiers.yaml and componentowners-policy.yaml.
#   3. repo-tiers.yaml's class/subproject values are from the documented
#      enum, not a typo.
#   4. Every team slug referenced anywhere (componentowners-policy.yaml's
#      `teams:` lists, repo-policy.yaml's `ruleset_bypass_teams`,
#      org-policy.yaml's global_admin_teams/global_maintain_teams/
#      subproject_committees) actually exists in generated/teams.yaml's
#      last snapshot. This is what would have caught two real typos hit
#      earlier in this project's life: "postgres-extensions-containers-
#      ownersa" and "admin" (singular) instead of "admins".
#   5. Every componentowners-policy.yaml entry has a "*" rule, and that
#      rule comes first, and names no individual users (only teams).
#      Every individual named on any path must be listed in that repo's
#      `reviewers:` in repo-tiers.yaml, and nobody holds more than one of
#      owners, contributors and reviewers in the same repo.
#   6. Every repo referenced in milestones-policy.yaml is one this
#      workspace actually manages (generated/managed-repos.yaml).
#
# Check 4 is only as fresh as generated/teams.yaml's last regeneration
# (scripts/update-teams.sh) -- a team created on GitHub but not yet synced
# into that snapshot will show as "unknown" here until the snapshot is
# refreshed. That's a deliberate tradeoff for staying credential-free.
#
# Usage: ruby scripts/validate-policy.rb
# Exit status: 0 if everything passes, 1 if any check fails.

require "yaml"

INFRA_ROOT = File.expand_path("..", __dir__)
errors = []

# GitHub's own repo permission names, as accepted by the teams/repos API
# (what repo-policy.yaml's extra_team_permissions values are passed to).
VALID_TEAM_PERMISSIONS = %w[read triage write maintain admin].freeze

def load_yaml(path, errors)
  YAML.load_file(path)
rescue Psych::SyntaxError => e
  errors << "#{path}: YAML syntax error -- #{e.message}"
  nil
end

files = {
  managed_repos: File.join(INFRA_ROOT, "generated", "managed-repos.yaml"),
  teams: File.join(INFRA_ROOT, "generated", "teams.yaml"),
  tiers: File.join(INFRA_ROOT, "repo-tiers.yaml"),
  componentowners: File.join(INFRA_ROOT, "componentowners-policy.yaml"),
  org_policy: File.join(INFRA_ROOT, "org-policy.yaml"),
  repo_policy: File.join(INFRA_ROOT, "repo-policy.yaml"),
  people: File.join(INFRA_ROOT, "people.yaml"),
  milestones_policy: File.join(INFRA_ROOT, "milestones-policy.yaml"),
}

files.each_value { |path| errors << "#{path}: file not found" unless File.file?(path) }
if errors.any?
  warn "Policy validation FAILED:"
  errors.each { |e| warn "  - #{e}" }
  exit 1
end

data = files.transform_values { |path| load_yaml(path, errors) }

if errors.empty?
  managed_repo_names = data[:managed_repos].fetch("repositories", []).map { |r| r["name"] }
  tier_repo_names = data[:tiers].fetch("repositories", []).map { |r| r["name"] }
  componentowners_names = data[:componentowners].fetch("repositories", []).map { |r| r["name"] }
  known_team_slugs = data[:teams].fetch("teams", []).map { |t| t["slug"] }

  # --- check 2: every managed repo has a tiers + componentowners entry ---
  (managed_repo_names - tier_repo_names).each do |name|
    errors << "#{name}: in managed-repos.yaml but missing from repo-tiers.yaml"
  end
  (managed_repo_names - componentowners_names).each do |name|
    errors << "#{name}: in managed-repos.yaml but missing from componentowners-policy.yaml"
  end

  # --- check 2b: forks are justified ---
  # generated/managed-repos.yaml marks a repo `fork: true` straight from
  # GitHub. A fork isn't org-authored code, so its repo-tiers.yaml entry has
  # to say why the org carries it (and each one's `upstream` must be set).
  tiers_by_name = data[:tiers].fetch("repositories", []).to_h { |r| [r["name"], r] }
  data[:managed_repos].fetch("repositories", []).each do |r|
    unless [true, false].include?(r["fork"])
      errors << "managed-repos.yaml: #{r['name']}: missing 'fork: true|false' (re-run scripts/update-managed-repos.sh)"
      next
    end
    next unless r["fork"]
    errors << "managed-repos.yaml: #{r['name']}: fork without an 'upstream'" if r["upstream"].to_s.empty?
    if tiers_by_name.dig(r["name"], "reason").to_s.strip.empty?
      errors << "repo-tiers.yaml: #{r['name']}: is a fork of #{r['upstream']} but has no 'reason' saying why the org carries it"
    end
  end

  # --- check 3: repo-tiers.yaml enum values ---
  valid_classes = %w[A B C n/a]
  valid_subprojects = %w[core supply-chain community-ecosystem extensibility org-control unclassified]
  data[:tiers].fetch("repositories", []).each do |entry|
    name = entry["name"]
    klass = entry["class"]
    subproject = entry["subproject"]
    errors << "repo-tiers.yaml: #{name}: class '#{klass}' is not one of #{valid_classes.join(', ')}" unless valid_classes.include?(klass)
    errors << "repo-tiers.yaml: #{name}: subproject '#{subproject}' is not one of #{valid_subprojects.join(', ')}" unless valid_subprojects.include?(subproject)

    # A Component Owner is a rung above Contributor, not alongside it:
    # someone promoted moves between the two lists. Holding both would
    # render them into both COMPONENT_OWNERS.md and CONTRIBUTORS.md in the
    # same repo, which reads as two different statuses at once.
    both = Array(entry["owners"]) & Array(entry["contributors"])
    unless both.empty?
      errors << "repo-tiers.yaml: #{name}: #{both.join(', ')} listed as both owner and contributor -- a promotion moves someone between the two, it doesn't add a second rung"
    end

    # Same for a Reviewer: they hold one rung of the ladder per repository.
    %w[owners contributors].each do |other|
      dup = Array(entry["reviewers"]) & Array(entry[other])
      next if dup.empty?

      errors << "repo-tiers.yaml: #{name}: #{dup.join(', ')} listed as both reviewer and #{other.chomp('s')} -- a promotion moves someone between rungs, it doesn't add a second one"
    end
  end

  # --- check 4: every referenced team slug actually exists (per last snapshot) ---
  referenced_teams = []

  data[:componentowners].fetch("repositories", []).each do |entry|
    next if entry["exception"]

    Array(entry["rules"]).each do |rule|
      Array(rule["teams"]).each { |t| referenced_teams << ["componentowners-policy.yaml (#{entry['name']}, #{rule['path']})", t] }
    end
  end

  # Every subproject a repo can be classified under needs its committee team
  # to exist, since subproject_committee_permission grants it by name.
  if data[:org_policy]["subproject_committee_permission"]
    permission = data[:org_policy]["subproject_committee_permission"]
    unless VALID_TEAM_PERMISSIONS.include?(permission)
      errors << "org-policy.yaml (subproject_committee_permission): '#{permission}' is not a GitHub repo permission (#{VALID_TEAM_PERMISSIONS.join(', ')})"
    end

    data[:tiers].fetch("repositories", []).map { |r| r["subproject"] }.uniq.compact.each do |sp|
      next if %w[org-control unclassified].include?(sp)

      referenced_teams << ["org-policy.yaml (subproject_committee_permission, #{sp})", "#{sp}-maintainers"]
    end
  end

  Array(data[:org_policy]["global_admin_teams"]).each { |t| referenced_teams << ["org-policy.yaml (global_admin_teams)", t] }
  Array(data[:org_policy]["global_maintain_teams"]).each { |t| referenced_teams << ["org-policy.yaml (global_maintain_teams)", t] }
  Hash(data[:org_policy]["subproject_committees"]).each_key { |t| referenced_teams << ["org-policy.yaml (subproject_committees)", t] }

  Array(data[:repo_policy]["repositories"]).each do |entry|
    Array(entry["ruleset_bypass_teams"]).each { |t| referenced_teams << ["repo-policy.yaml (#{entry['name']}, ruleset_bypass_teams)", t] }

    # extra_team_permissions entries are "team:permission" pairs, so the
    # slug has to be split back out before it can be checked like any other
    # team reference -- and a malformed pair is worth catching here rather
    # than in fix-repo-settings.sh's awk, which would just skip it.
    Array(entry["extra_team_permissions"]).each do |pair|
      slug, permission = pair.to_s.split(":", 2)
      source = "repo-policy.yaml (#{entry['name']}, extra_team_permissions)"

      if slug.to_s.empty? || permission.to_s.empty?
        errors << "#{source}: '#{pair}' is not a 'team:permission' pair"
        next
      end

      unless VALID_TEAM_PERMISSIONS.include?(permission)
        errors << "#{source}: '#{permission}' is not a GitHub repo permission (#{VALID_TEAM_PERMISSIONS.join(', ')})"
      end

      referenced_teams << [source, slug]
    end
  end

  referenced_teams.each do |source, slug|
    next if known_team_slugs.include?(slug)

    errors << "#{source}: references team '#{slug}', which is not in generated/teams.yaml's last snapshot (typo, or teams.yaml needs a refresh via scripts/update-teams.sh)"
  end

  # --- check 5: the "*" rule exists and comes first ---
  #
  # render-codeowners.rb locates the "*" rule by searching the list, not by
  # position, so a "*" placed after a path-scoped rule still supplies the
  # base owners it prepends to every other rule -- while also being written
  # out after those rules. CODEOWNERS honors only the last matching pattern
  # for a path, so that trailing "*" line then overrides every path rule
  # above it, collapsing the whole file back to the general owners. Both the
  # policy entry and the rendered file still look plausible, which is what
  # makes the ordering worth asserting here rather than leaving it to review.
  data[:componentowners].fetch("repositories", []).each do |entry|
    next if entry["exception"]

    # Array(), not #fetch("rules", []): a "rules:" key present but empty
    # (nil, a plausible typo) fails #fetch's default substitution -- fetch
    # only falls back when the key is absent, not when it maps to nil --
    # and .map on nil raises instead of producing the intended error below.
    paths = Array(entry["rules"]).map { |r| r["path"] }

    if paths.empty?
      errors << "componentowners-policy.yaml: #{entry['name']}: has no rules at all"
    elsif !paths.include?("*")
      errors << "componentowners-policy.yaml: #{entry['name']}: has no '*' rule, so the repo would be left with no general owners"
    elsif paths.first != "*"
      errors << "componentowners-policy.yaml: #{entry['name']}: the '*' rule must come first, but #{paths.first.inspect} does -- a '*' rendered after path-scoped rules overrides all of them"
    elsif paths.count("*") > 1
      errors << "componentowners-policy.yaml: #{entry['name']}: has #{paths.count('*')} '*' rules -- render-codeowners.rb emits one line per rule in file order, so a later '*' silently overrides every path-scoped rule above it"
    end
  end

  # A `*` rule carries ownership, so it names teams only. An individual on it
  # would be a repo-wide Reviewer, but a Reviewer is trusted with named
  # paths, and the owners already co-own every path.
  data[:componentowners].fetch("repositories", []).each do |entry|
    Array(entry["rules"]).each do |rule|
      next unless rule["path"] == "*" && !Array(rule["users"]).empty?

      errors << "componentowners-policy.yaml: #{entry['name']}: the '*' rule names individual users (#{Array(rule['users']).join(', ')}) -- the '*' line is the owners' fallback; list a Reviewer under `reviewers:` in repo-tiers.yaml, and name them on a path-scoped rule only if they should be requested there"
    end
  end

  # Anyone a CODEOWNERS path names must hold the Reviewer rung, which is
  # what grants them Write (GitHub ignores a code owner without it).
  reviewers_by_repo = data[:tiers].fetch("repositories", []).to_h { |r| [r["name"], Array(r["reviewers"]) + Array(r["owners"])] }
  data[:componentowners].fetch("repositories", []).each do |entry|
    Array(entry["rules"]).each do |rule|
      Array(rule["users"]).each do |u|
        next if reviewers_by_repo.fetch(entry["name"], []).include?(u)

        errors << "componentowners-policy.yaml: #{entry['name']}, #{rule['path']}: names #{u}, who is not in that repo's reviewers: (or owners:) in repo-tiers.yaml -- add them there, which is what grants Write"
      end
    end
  end

  # --- check 6: every repo referenced in milestones-policy.yaml is managed ---
  data[:milestones_policy].fetch("milestones", []).each do |m|
    title = m["title"]
    Array(m["repos"]).each do |repo|
      next if managed_repo_names.include?(repo)

      errors << "milestones-policy.yaml (#{title}): references repo '#{repo}', which is not in generated/managed-repos.yaml (typo, or the repo isn't cloned/managed here)"
    end
  end
end

if errors.empty?
  puts "Policy validation passed: #{files.size} files parsed, #{data[:managed_repos]&.fetch('repositories', [])&.size || 0} managed repos cross-checked."
  exit 0
else
  warn "Policy validation FAILED:"
  errors.each { |e| warn "  - #{e}" }
  exit 1
end
