#!/usr/bin/env ruby
# frozen_string_literal: true
#
# Copyright (C) 2026 Jory A. Pratt, W5GLE <geekypenguin@gmail.com>
#
# This program is free software; you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 2 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License along
# with this program; if not, write to the Free Software Foundation, Inc.,
# 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.
#
# monitor-asl3-keyed.rb - Disconnect linked nodes that stay keyed too long.
#
# Polls app_rpt for adjacent links whose receive key is stuck (RPT_ALINKS ...K).
# If a remote node holds the air longer than the timeout, drop that link so it
# cannot keep the local transmitter up.
#
# Each successful timeout disconnect is recorded. If the same remote is dropped
# more than three times in 24 hours, it is blacklisted and disconnected on sight
# until a local operator clears the listing after the remote reports control of
# their node.

require 'fileutils'
require 'json'
require 'open3'
require 'optparse'
require 'time'

DEFAULT_TIMEOUT = 180
DEFAULT_INTERVAL = 240
DISCONNECT_WINDOW = 24 * 60 * 60
BLACKLIST_AFTER = 3
STATE_DIR = '/var/lib/monitor-asl3-keyed'
STATE_FILE = File.join(STATE_DIR, 'state.json')
LOCK_FILE = File.join(STATE_DIR, 'lock')
INSTALL_PATH = '/usr/local/sbin/monitor-asl3-keyed.rb'
SYSTEMD_UNIT = '/etc/systemd/system/monitor-asl3-keyed.service'
NODE_RE = /\A[A-Za-z0-9]+\z/
ALINK_RE = /([A-Za-z0-9]+)([TRLC])([KU])/

options = {
  timeout: DEFAULT_TIMEOUT,
  interval: DEFAULT_INTERVAL,
  once: false,
  dry_run: false,
  nodes: [],
  excludes: [],
  install: false,
  uninstall: false,
  list: false,
  unblacklist: []
}

OptionParser.new do |opts|
  opts.banner = "Usage: #{$PROGRAM_NAME} [options]"
  opts.on('--timeout SECONDS', Integer, "Disconnect after this keyed time (default: #{DEFAULT_TIMEOUT})") do |n|
    options[:timeout] = n
  end
  opts.on('--interval SECONDS', Integer, "Poll interval for continuous mode (default: #{DEFAULT_INTERVAL})") do |n|
    options[:interval] = n
  end
  opts.on('--once', 'Run one poll cycle and exit (for cron)') do
    options[:once] = true
  end
  opts.on('--dry-run', 'Report stuck keys without disconnecting') do
    options[:dry_run] = true
  end
  opts.on('--node NODE', 'Watch only this local node (repeatable)') do |node|
    options[:nodes] << node
  end
  opts.on('--exclude NODE', 'Never disconnect this remote node (repeatable)') do |node|
    options[:excludes] << node
  end
  opts.on('--list', 'Show recent timeout disconnects and the blacklist') do
    options[:list] = true
  end
  opts.on('--unblacklist NODE', 'Clear a blacklist after the remote reports node control (repeatable)') do |node|
    options[:unblacklist] << node
  end
  opts.on('--install', 'Install a systemd service and start it') do
    options[:install] = true
  end
  opts.on('--uninstall', 'Stop and remove the systemd service') do
    options[:uninstall] = true
  end
end.parse!

def abort_error(message)
  warn "ERROR: #{message}"
  exit 1
end

def validate_node!(node, label)
  abort_error("#{label} must be an AllStar node number or name") unless node.to_s.match?(NODE_RE)
end

abort_error('--timeout must be at least 30 seconds') if options[:timeout] < 30
abort_error('--interval must be at least 2 seconds') if options[:interval] < 2
abort_error('Run as root (sudo) so Asterisk CLI and state files are available') if Process.uid != 0
options[:nodes].each { |node| validate_node!(node, '--node') }
options[:excludes].each { |node| validate_node!(node, '--exclude') }
options[:unblacklist].each { |node| validate_node!(node, '--unblacklist') }

def asterisk_binary
  candidates = %w[
    /usr/sbin/asterisk
    /usr/bin/asterisk
    /usr/local/sbin/asterisk
    /usr/local/bin/asterisk
  ]
  found = candidates.find { |path| File.executable?(path) }
  return found if found

  path_dirs = ENV.fetch('PATH', '').split(':') + %w[/usr/sbin /sbin]
  path_dirs.uniq.each do |dir|
    candidate = File.join(dir, 'asterisk')
    return candidate if File.executable?(candidate)
  end
  nil
end

ASTERISK = asterisk_binary

def asterisk_rx(command)
  abort_error('asterisk binary not found') if ASTERISK.nil?

  output, status = Open3.capture2e(ASTERISK, '-rx', command)
  [output, status.success?]
end

def require_asl3!
  abort_error('/etc/asterisk/rpt.conf missing — not an ASL3 node') unless File.file?('/etc/asterisk/rpt.conf')
  abort_error('asterisk binary not found') if ASTERISK.nil?
end

def local_nodes
  output, ok = asterisk_rx('rpt localnodes')
  abort_error("Could not list local nodes: #{output.strip}") unless ok

  output.each_line.map(&:strip).select { |line| line.match?(NODE_RE) && line !~ /\ANode\z/i }
end

def parse_alinks(text)
  links = []
  text.to_s.split(',').drop(1).each do |entry|
    match = entry.strip.match(/\A#{ALINK_RE}\z/)
    next unless match

    links << {
      name: match[1],
      mode: match[2],
      keyed: match[3] == 'K'
    }
  end
  links
end

def node_variables(node)
  output, ok = asterisk_rx("rpt show variables #{node}")
  unless ok && output.include?('RPT_ALINKS=')
    fallback, fallback_ok = asterisk_rx("rpt showvars #{node}")
    output = fallback if fallback_ok
  end

  vars = {}
  output.each_line do |line|
    key, value = line.strip.split('=', 2)
    vars[key] = value if key && value
  end
  vars
end

def permanent_link?(local_node, remote_node)
  output, = asterisk_rx("rpt lstats #{local_node}")
  output.each_line.any? do |line|
    fields = line.split
    fields[0] == remote_node && line.include?('(permanent)')
  end
end

def disconnect_link!(local_node, remote_node)
  command = permanent_link?(local_node, remote_node) ? 11 : 1
  output, ok = asterisk_rx("rpt cmd #{local_node} ilink #{command} #{remote_node}")
  [ok && !output.match?(/busy|unknown|error/i), output.strip]
end

def empty_state
  { 'keyed' => {}, 'disconnects' => {}, 'blacklist' => {} }
end

def normalize_state(raw)
  state = empty_state
  return state unless raw.is_a?(Hash)

  if raw.key?('keyed') || raw.key?('disconnects') || raw.key?('blacklist')
    state['keyed'] = raw['keyed'].is_a?(Hash) ? raw['keyed'] : {}
    state['disconnects'] = raw['disconnects'].is_a?(Hash) ? raw['disconnects'] : {}
    state['blacklist'] = raw['blacklist'].is_a?(Hash) ? raw['blacklist'] : {}
  else
    # Older keyed-only format: { local_node => { remote => { keyed_since } } }
    state['keyed'] = raw
  end
  state
end

def load_state
  return empty_state unless File.file?(STATE_FILE)

  normalize_state(JSON.parse(File.read(STATE_FILE)))
rescue JSON::ParserError
  empty_state
end

def save_state(state)
  FileUtils.mkdir_p(STATE_DIR, mode: 0o700)
  tmp = "#{STATE_FILE}.#{Process.pid}"
  File.write(tmp, JSON.pretty_generate(state))
  File.chmod(0o600, tmp)
  File.rename(tmp, STATE_FILE)
end

def with_lock
  FileUtils.mkdir_p(STATE_DIR, mode: 0o700)
  File.open(LOCK_FILE, File::RDWR | File::CREAT, 0o600) do |lock|
    lock.flock(File::LOCK_EX)
    yield
  end
end

def log(message)
  puts "#{Time.now.utc.iso8601} #{message}"
  $stdout.flush
end

def iso_time(epoch)
  Time.at(epoch.to_i).utc.iso8601
end

def prune_disconnects!(state, now)
  state['disconnects'].keys.each do |remote|
    kept = Array(state['disconnects'][remote]).select do |entry|
      entry.is_a?(Hash) && (now - entry['at'].to_i) < DISCONNECT_WINDOW
    end
    if kept.empty?
      state['disconnects'].delete(remote)
    else
      state['disconnects'][remote] = kept
    end
  end
end

def recent_disconnect_count(state, remote)
  Array(state['disconnects'][remote]).size
end

def record_disconnect!(state, local_node, remote, now)
  prune_disconnects!(state, now)
  list = Array(state['disconnects'][remote])
  list << { 'at' => now, 'local' => local_node }
  state['disconnects'][remote] = list
  list.size
end

def blacklisted?(state, remote)
  state['blacklist'].key?(remote)
end

def blacklist_remote!(state, remote, count, now)
  state['blacklist'][remote] = {
    'since' => now,
    'count' => count,
    'reason' => "disconnected #{count} times in 24 hours"
  }
end

def list_state!
  with_lock do
    state = load_state
    prune_disconnects!(state, Time.now.to_i)
    save_state(state)

    puts 'Timeout disconnects in the last 24 hours:'
    if state['disconnects'].empty?
      puts '  (none)'
    else
      state['disconnects'].keys.sort.each do |remote|
        events = state['disconnects'][remote]
        stamps = events.map { |entry| "#{iso_time(entry['at'])} via #{entry['local']}" }
        puts "  #{remote}: #{events.size} (#{stamps.join('; ')})"
      end
    end

    puts 'Blacklist (held until the remote reports node control):'
    if state['blacklist'].empty?
      puts '  (none)'
    else
      state['blacklist'].keys.sort.each do |remote|
        entry = state['blacklist'][remote] || {}
        puts "  #{remote}: since #{iso_time(entry['since'])} — #{entry['reason']}"
      end
    end
  end
end

def unblacklist_nodes!(nodes)
  missing = []
  with_lock do
    state = load_state
    nodes.each do |remote|
      unless blacklisted?(state, remote)
        missing << remote
        next
      end

      state['blacklist'].delete(remote)
      state['disconnects'].delete(remote)
      log "[OK] #{remote}: removed from blacklist and cleared 24-hour disconnect history"
    end
    save_state(state)
  end

  abort_error("Not blacklisted: #{missing.join(', ')}") unless missing.empty?
end

def watched_nodes(options)
  available = local_nodes
  abort_error('No local app_rpt nodes found') if available.empty?

  requested = options[:nodes]
  return available if requested.empty?

  missing = requested - available
  abort_error("Unknown local node(s): #{missing.join(', ')}") unless missing.empty?
  requested
end

def drop_remote!(options, local_node, remote, reason)
  if options[:excludes].include?(remote)
    log "[WARN] #{local_node}: #{remote} #{reason} but is excluded"
    return false
  end

  if options[:dry_run]
    log "[DRY-RUN] #{local_node}: would disconnect #{remote} (#{reason})"
    return false
  end

  ok, detail = disconnect_link!(local_node, remote)
  if ok
    log "[ACTION] #{local_node}: disconnected #{remote} (#{reason})"
    true
  else
    log "[WARN] #{local_node}: failed to disconnect #{remote}: #{detail}"
    false
  end
end

def poll_once(options)
  now = Time.now.to_i
  timeout = options[:timeout]
  actions = 0

  with_lock do
    state = load_state
    prune_disconnects!(state, now)

    watched_nodes(options).each do |local_node|
      vars = node_variables(local_node)
      if vars.empty?
        log "[WARN] #{local_node}: could not read app_rpt variables"
        next
      end

      if vars['RPT_RXKEYED'] == '1'
        log "[INFO] #{local_node}: local RF receiver is keyed"
      end

      links = parse_alinks(vars['RPT_ALINKS'])
      node_state = state['keyed'][local_node] ||= {}
      keyed_now = {}
      dropped = {}

      links.each do |link|
        remote = link[:name]
        next unless remote.match?(NODE_RE)
        next unless blacklisted?(state, remote)

        if drop_remote!(options, local_node, remote, 'blacklisted until node control is reported')
          dropped[remote] = true
          node_state.delete(remote)
          actions += 1
        elsif options[:dry_run] && !options[:excludes].include?(remote)
          dropped[remote] = true
          actions += 1
        end
      end

      links.each do |link|
        remote = link[:name]
        next unless remote.match?(NODE_RE)
        next if dropped[remote]
        next unless link[:keyed]

        keyed_now[remote] = true
        entry = node_state[remote] ||= { 'keyed_since' => now }
        keyed_for = now - entry['keyed_since'].to_i
        entry['last_seen'] = now

        if keyed_for < timeout
          if keyed_for >= 60
            log "[INFO] #{local_node}: #{remote} keyed for #{keyed_for}s (limit #{timeout}s)"
          end
          next
        end

        reason = "keyed for #{keyed_for}s"
        unless drop_remote!(options, local_node, remote, reason)
          if options[:dry_run] && !options[:excludes].include?(remote)
            pending = recent_disconnect_count(state, remote) + 1
            if pending > BLACKLIST_AFTER
              log "[DRY-RUN] #{local_node}: would blacklist #{remote} after #{pending} timeout disconnects in 24 hours"
            end
            actions += 1
          end
          next
        end

        node_state.delete(remote)
        actions += 1
        count = record_disconnect!(state, local_node, remote, now)
        log "[INFO] #{local_node}: #{remote} timeout disconnects in 24 hours: #{count}"
        next unless count > BLACKLIST_AFTER
        next if blacklisted?(state, remote)

        blacklist_remote!(state, remote, count, now)
        log "[ACTION] #{remote}: blacklisted until the remote reports control of their node"
      end

      node_state.keys.each do |remote|
        node_state.delete(remote) unless keyed_now[remote]
      end
      state['keyed'].delete(local_node) if node_state.empty?
    end
    save_state(state)
  end

  actions
end

def install_service!(options)
  source = File.expand_path($PROGRAM_NAME)
  abort_error('--install requires running this script from a file, not a pipe') unless File.file?(source)
  FileUtils.cp(source, INSTALL_PATH) unless source == INSTALL_PATH
  File.chmod(0o755, INSTALL_PATH)

  extra = []
  extra.concat(['--timeout', options[:timeout].to_s]) if options[:timeout] != DEFAULT_TIMEOUT
  extra.concat(['--interval', options[:interval].to_s]) if options[:interval] != DEFAULT_INTERVAL
  options[:nodes].each { |node| extra.concat(['--node', node]) }
  options[:excludes].each { |node| extra.concat(['--exclude', node]) }
  extra << '--dry-run' if options[:dry_run]

  File.write(SYSTEMD_UNIT, <<~UNIT)
    [Unit]
    Description=Disconnect ASL3 links that stay keyed too long
    After=asterisk.service
    Wants=asterisk.service

    [Service]
    Type=simple
    ExecStart=#{INSTALL_PATH} #{extra.join(' ')}
    Restart=always
    RestartSec=5

    [Install]
    WantedBy=multi-user.target
  UNIT

  abort_error('systemctl daemon-reload failed') unless system('systemctl', 'daemon-reload')
  abort_error('failed to enable monitor-asl3-keyed.service') unless system('systemctl', 'enable', '--now', 'monitor-asl3-keyed.service')
  log "[OK] Installed and started monitor-asl3-keyed.service"
end

def uninstall_service!
  system('systemctl', 'disable', '--now', 'monitor-asl3-keyed.service', out: File::NULL, err: File::NULL)
  FileUtils.rm_f(SYSTEMD_UNIT)
  FileUtils.rm_f(INSTALL_PATH)
  system('systemctl', 'daemon-reload')
  log '[OK] Removed monitor-asl3-keyed.service'
end

if options[:uninstall]
  require_asl3!
  uninstall_service!
  exit 0
end

if options[:install]
  require_asl3!
  install_service!(options)
  exit 0
end

if options[:list]
  list_state!
  exit 0
end

unless options[:unblacklist].empty?
  unblacklist_nodes!(options[:unblacklist])
  exit 0
end

require_asl3!

log "Watching keyed links (timeout=#{options[:timeout]}s, interval=#{options[:interval]}s#{options[:dry_run] ? ', dry-run' : ''})"

if options[:once]
  poll_once(options)
  exit 0
end

loop do
  begin
    poll_once(options)
  rescue StandardError => e
    log "[WARN] poll failed: #{e.class}: #{e.message}"
  end
  sleep options[:interval]
end
