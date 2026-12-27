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
# setup-asl3-gps.rb - Interactive ASL3 APRS setup (fixed or mobile)
#
# Configures app_gps for APRS-IS beacons on AllStarLink v3.
# Fixed:  lat/lon/elev only (no gpsd; repeaters, hubs, radioless nodes)
# Mobile: native gpsd via gpsd_host/gpsd_port in gps.conf (shared GPS on :2947)

require 'fileutils'

ASTERISK_GPSD_DROPIN = '/etc/systemd/system/asterisk.service.d/gpsd.conf'
LEGACY_NMEA_BRIDGE_UNIT = '/etc/systemd/system/gpsd-nmea-bridge.service'
LEGACY_NMEA_BRIDGE_SCRIPT = '/usr/local/sbin/gpsd-nmea-bridge'
LEGACY_GPS_BRIDGE_DROPIN = '/etc/systemd/system/asterisk.service.d/gps-bridge.conf'
GPSD_HOST = '127.0.0.1'
GPSD_PORT = 2947
GPSD_USB_BAUD = 115_200

MASKED_SECRET = '*****'

APRS_SERVERS = {
  'rotate' => 'rotate.aprs2.net',
  'noam' => 'noam.aprs2.net',
  'soam' => 'soam.aprs2.net',
  'euro' => 'euro.aprs2.net',
  'asia' => 'asia.aprs2.net',
  'aunz' => 'aunz.aprs2.net'
}.freeze

# APRS PHG digit tables (single digit 0-9 in gps.conf).
# See http://www.aprs.org/aprsdos-pix/phg.txt
PHG_POWER_WATTS = [0, 1, 4, 9, 16, 25, 36, 49, 64, 81].freeze
PHG_HEIGHT_FEET = [10, 20, 40, 80, 160, 320, 640, 1280, 2560, 5120].freeze
PHG_GAIN_DBI    = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9].freeze
PHG_DIR_DEGREES = ['omni', 45, 90, 135, 180, 225, 270, 315, 360, 'n/a'].freeze

# Decimal places written to gps.conf (matches app_gps template conventions).
LAT_LON_DECIMALS = 4   # ~11 m position precision
ELEV_DECIMALS = 1        # meters above sea level
FREQ_DECIMALS = 3        # MHz (e.g. 443.075)
TONE_DECIMALS = 1        # Hz (e.g. 103.5)

PRESETS = {
  'fixed' => {
    interval: 1800,
    icon: '-',
    icontable: '/',
    power: 3,
    height: 5,
    gain: 3,
    dir: 0,
    comment: 'ASL3 Node'
  },
  'mobile' => {
    interval: 180,
    icon: '>',
    icontable: '/',
    power: 2,
    height: 1,
    gain: 1,
    dir: 0,
    comment: 'ASL3 Mobile Node'
  }
}.freeze

def interactive_input
  return $stdin if $stdin.tty?

  File.open('/dev/tty', 'r')
rescue Errno::ENOENT, Errno::EACCES, Errno::EPERM
  abort <<~MSG.strip
    ERROR: Interactive terminal required.
    Run from a TTY: sudo ruby #{File.basename($PROGRAM_NAME)}
  MSG
end

def ask(input, prompt, default: nil)
  suffix = default.nil? ? '' : " [default: #{default}]"
  print "#{prompt}#{suffix}: "
  line = input.gets
  abort 'ERROR: Input interrupted.' if line.nil?

  value = line.chomp.strip
  value.empty? && !default.nil? ? default.to_s : value
end

def ask_yes_no(input, prompt, default: true)
  default_label = default ? 'Y/n' : 'y/N'
  answer = ask(input, "#{prompt} (#{default_label})", default: nil)
  return default if answer.empty?

  answer.match?(/\A[Yy]/)
end

def ask_choice(input, prompt, choices, default:)
  puts prompt
  choices.each_with_index do |choice, idx|
    marker = choice == default ? ' (default)' : ''
    puts "  #{idx + 1}) #{choice}#{marker}"
  end
  answer = ask(input, 'Choose', default: '1')
  idx = answer.to_i
  return choices[idx - 1] if idx.between?(1, choices.length)

  default
end

def calculate_aprs_passcode(callsign)
  call = callsign.split('-', 2).first.upcase
  code = 0x73e2
  call.each_char.with_index { |ch, i| code ^= ch.ord << (i.even? ? 8 : 0) }
  (code & 0x7fff).to_s
end

def format_decimal(value, places)
  format("%.#{places}f", value.to_f)
end

def ask_decimal(input, prompt, places:, example:, default: nil, required: false)
  puts "  Use #{places} decimal place#{'s' unless places == 1} (e.g. #{example})"
  raw = ask(input, prompt, default: default)
  abort "ERROR: #{prompt} is required." if required && raw.empty?

  value = raw.to_f
  abort "ERROR: #{prompt} must be a number." unless value.finite?

  formatted = format_decimal(value, places)
  puts "  => stored as #{formatted}" unless raw == formatted
  formatted
end

def nearest_digit(values, target)
  target = target.to_f
  best = 0
  best_diff = Float::INFINITY
  values.each_with_index do |value, idx|
    diff = (value.to_f - target).abs
    next unless diff < best_diff

    best = idx
    best_diff = diff
  end
  best
end

def phg_power_label(digit)
  watts = PHG_POWER_WATTS.fetch(digit)
  watts.zero? ? 'comment-only (power=0 sends comment without PHG)' : "#{watts} W"
end

def phg_height_label(digit)
  "#{PHG_HEIGHT_FEET.fetch(digit)} ft HAAT"
end

def phg_gain_label(digit)
  "#{PHG_GAIN_DBI.fetch(digit)} dBi"
end

def phg_dir_label(digit)
  PHG_DIR_DEGREES.fetch(digit).to_s
end

def print_phg_table(name, values, unit)
  puts "  #{name} digit => APRS value"
  values.each_with_index do |value, digit|
    puts format('    %d => %s %s', digit, value, unit)
  end
end

def ask_phg_digit(input, name, values, unit, default_digit, real_prompt: nil)
  puts
  puts "--- #{name} (gps.conf: single digit 0-9) ---"
  print_phg_table(name, values, unit)
  puts
  puts "Default for this setup: #{default_digit} => #{values.fetch(default_digit)} #{unit}"
  raw = ask(input, "Enter #{name.downcase} digit (0-9), or a real #{real_prompt || unit} value", default: default_digit.to_s)

  if raw.match?(/\A\d\z/)
    digit = raw.to_i
  else
    digit = nearest_digit(values, raw)
    puts "  => nearest digit #{digit} (#{values.fetch(digit)} #{unit})"
  end

  unless digit.between?(0, 9)
    abort "ERROR: #{name} must be a digit 0-9 or a numeric #{unit} value."
  end

  digit
end

def ask_elevation_meters(input, default:)
  puts
  puts '--- Antenna elevation (gps.conf: elev) ---'
  puts '  This is height above sea level in METERS — NOT HAAT.'
  puts '  HAAT is configured separately via the height PHG digit above.'
  ask_decimal(
    input,
    'Enter antenna elevation in meters',
    places: ELEV_DECIMALS,
    example: '123.4',
    default: default
  ).to_f
end

def ask_coordinates(input, mobile:)
  puts
  if mobile
    puts '--- GPS fallback position (used when receiver has no satellite lock) ---'
  else
    puts '--- Fixed position ---'
  end
  puts "  gps.conf stores lat/lon with #{LAT_LON_DECIMALS} decimal places (~11 m precision)."
  lat = ask_decimal(
    input,
    'Latitude in decimal degrees (+N)',
    places: LAT_LON_DECIMALS,
    example: '32.9143',
    required: true
  ).to_f
  lon = ask_decimal(
    input,
    'Longitude in decimal degrees (-W for US)',
    places: LAT_LON_DECIMALS,
    example: '-97.1169',
    required: true
  ).to_f
  abort 'ERROR: Latitude must be between -90 and 90.' unless lat.between?(-90, 90)
  abort 'ERROR: Longitude must be between -180 and 180.' unless lon.between?(-180, 180)

  [lat, lon]
end

def beacon_comment(user_comment, rf_freq, rf_tone)
  return user_comment if rf_freq.empty?

  parts = ["#{rf_freq}MHz"]
  unless rf_tone.empty? || rf_tone == '0' || rf_tone == '0.0'
    parts << "T#{rf_tone}"
  end
  parts << user_comment unless user_comment.empty?
  parts.join(' ')
end

def run!(*args)
  return if system(*args)

  abort "ERROR: Command failed: #{args.join(' ')}"
end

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

def require_asl3!
  abort 'ERROR: Not an ASL3 node: /etc/asterisk/rpt.conf missing.' unless File.file?('/etc/asterisk/rpt.conf')
  abort 'ERROR: Not an ASL3 node: /etc/asterisk/modules.conf missing.' unless File.file?('/etc/asterisk/modules.conf')
  abort 'ERROR: asterisk not found (expected /usr/sbin/asterisk).' if asterisk_binary.nil?
end

def strip_asterisk_inline_comment(text)
  quoted = false
  text.chars.each_with_index do |ch, idx|
    quoted = !quoted if ch == '"'
    return text[0...idx].rstrip if ch == ';' && !quoted
  end
  text
end

def asterisk_include_paths(spec, conf_dir)
  spec = spec.strip
  spec = Regexp.last_match(1) if spec =~ /\A"(.*)"\z/
  spec = File.expand_path(spec, conf_dir) unless spec.start_with?('/')
  matches = Dir.glob(spec).sort
  matches.empty? ? [spec] : matches
end

def asterisk_moddir_from_cli
  bin = asterisk_binary
  return nil if bin.nil?

  output = `#{bin} -rx 'core show settings' 2>/dev/null`
  return Regexp.last_match(1) if output =~ /Module directory:\s+(\S+)/i

  nil
end

def asterisk_moddir(conf = '/etc/asterisk/asterisk.conf', seen = {})
  conf = File.expand_path(conf)
  return nil unless File.file?(conf)
  return nil if seen[conf]

  seen[conf] = true
  moddir = nil
  conf_dir = File.dirname(conf)

  File.foreach(conf) do |line|
    stripped = strip_asterisk_inline_comment(line).strip
    next if stripped.empty?

    if stripped =~ /\A#(try)?include\s+(.+)\z/i
      optional = !Regexp.last_match(1).nil?
      asterisk_include_paths(Regexp.last_match(2), conf_dir).each do |include_path|
        next if optional && !File.file?(include_path) && Dir.glob(include_path).empty?
        included = asterisk_moddir(include_path, seen)
        moddir = included if included
      end
      next
    end

    next if stripped.start_with?('#')
    moddir = Regexp.last_match(1) if stripped =~ /\Aastmoddir\s*=>?\s*(\S+)/
  end
  moddir
end

def app_gps_fallback_paths
  Dir.glob('/usr/lib/*/asterisk/modules/app_gps.so') +
    %w[
      /usr/lib/asterisk/modules/app_gps.so
      /usr/lib64/asterisk/modules/app_gps.so
      /usr/local/lib/asterisk/modules/app_gps.so
    ]
end

def module_supports_native_gpsd?(path)
  File.file?(path) && File.binread(path).include?('gpsd_host')
end

def native_gpsd_supported?
  moddir = asterisk_moddir_from_cli || asterisk_moddir
  if moddir
    return module_supports_native_gpsd?(File.join(moddir, 'app_gps.so'))
  end

  app_gps_fallback_paths.uniq.any? { |path| module_supports_native_gpsd?(path) }
end

def require_native_gpsd!
  return if native_gpsd_supported?

  abort <<~MSG.strip
    ERROR: This node's app_gps does not support native gpsd (gpsd_host).
    Upgrade asl3-asterisk to 3.11.0 or newer, then re-run mobile setup.
  MSG
end

def package_installed?(pkg)
  `dpkg-query -W -f='${Status}' #{pkg} 2>/dev/null`.include?('install ok installed')
end

def ensure_packages!(*packages)
  missing = packages.reject { |pkg| package_installed?(pkg) }
  return if missing.empty?

  puts "\n--- Installing packages: #{missing.join(' ')} ---"
  unless system('env', 'DEBIAN_FRONTEND=noninteractive', 'apt-get', 'update', '-qq') &&
         system('env', 'DEBIAN_FRONTEND=noninteractive', 'apt-get', 'install', '-y', '--no-install-recommends', *missing)
    abort 'ERROR: Package installation failed.'
  end
end

def warn_unless_gps_device!(device)
  return if File.exist?(device)

  puts "[WARN] GPS device #{device} not found. Plug in the receiver; gpsd will start when it appears."
end

def enable_app_gps!(modules_conf)
  return unless File.exist?(modules_conf)

  content = File.read(modules_conf)
  return if content.match?(/^\s*load\s*[=:>]+\s*app_gps\.so\b/im)

  updated = content
            .gsub(/^\s*;+\s*noload\s*[=:>]+\s*app_gps\.so.*$/i, 'load = app_gps.so                     ; GPS Interface')
            .gsub(/^\s*noload\s*[=:>]+\s*app_gps\.so.*$/i, 'load = app_gps.so                     ; GPS Interface')

  if updated == content
    FileUtils.cp(modules_conf, "#{modules_conf}.bak") if File.exist?(modules_conf)
    File.open(modules_conf, 'a') do |f|
      f.puts
      f.puts '; Added by setup-asl3-gps.rb'
      f.puts 'load = app_gps.so                     ; GPS Interface'
    end
    puts "[OK] Appended load app_gps.so to #{modules_conf}"
    return
  end

  FileUtils.cp(modules_conf, "#{modules_conf}.bak")
  File.write(modules_conf, updated)
  puts "[OK] Enabled app_gps.so in #{modules_conf}"
end

def remove_legacy_nmea_bridge!
  had_unit = File.file?(LEGACY_NMEA_BRIDGE_UNIT)
  had_script = File.exist?(LEGACY_NMEA_BRIDGE_SCRIPT)
  had_dropin = File.file?(LEGACY_GPS_BRIDGE_DROPIN)
  return unless had_unit || had_script || had_dropin

  system('systemctl', 'disable', '--now', 'gpsd-nmea-bridge.service',
         out: File::NULL, err: File::NULL)
  FileUtils.rm_f(LEGACY_NMEA_BRIDGE_UNIT)
  FileUtils.rm_f(LEGACY_NMEA_BRIDGE_SCRIPT)
  FileUtils.rm_f(LEGACY_GPS_BRIDGE_DROPIN)
  system('systemctl', 'daemon-reload', out: File::NULL, err: File::NULL)
  puts '[OK] Removed legacy gpsd-nmea-bridge (/dev/rptgps) pieces'
end

def install_asterisk_after_gpsd!
  FileUtils.mkdir_p(File.dirname(ASTERISK_GPSD_DROPIN))
  File.write(ASTERISK_GPSD_DROPIN, <<~DROPIN)
    [Unit]
    After=gpsd.service
    Wants=gpsd.service
  DROPIN
  run!('systemctl', 'daemon-reload')
  puts '[OK] Asterisk will start after gpsd.service'
end

def setup_mobile_gps!(gps_device)
  # Native app_gps gpsd support: daemon + clients only (no socat / PTY bridge).
  ensure_packages!('gpsd', 'gpsd-clients')
  remove_legacy_nmea_bridge!

  puts "\n--- Writing /etc/default/gpsd ---"
  File.write('/etc/default/gpsd', <<~GPSD)
    # /etc/default/gpsd - written by #{File.basename($PROGRAM_NAME)}
    START_DAEMON="true"
    USBAUTO="false"
    DEVICES="#{gps_device}"
    GPSD_OPTIONS="-n -s #{GPSD_USB_BAUD}"
    OPTIONS=""
  GPSD

  unless system('systemctl', 'enable', 'gpsd.socket', 'gpsd.service')
    run!('systemctl', 'enable', 'gpsd.service')
  end
  run!('systemctl', 'restart', 'gpsd.service')
  puts "[OK] gpsd enabled (shared GPS on #{GPSD_HOST}:#{GPSD_PORT})."

  install_asterisk_after_gpsd!
end

def build_gps_conf(config)
  lines = []
  lines << "; /etc/asterisk/gps.conf - written by #{File.basename($PROGRAM_NAME)}"
  lines << "; Mode: #{config[:mode]}"
  if config[:mobile]
    if config[:radioless]
      lines << "; Mobile radioless: live GPS via native gpsd (#{GPSD_HOST}:#{GPSD_PORT})"
    else
      lines << "; Mobile: live GPS via native gpsd (#{GPSD_HOST}:#{GPSD_PORT})"
    end
  elsif config[:radioless]
    lines << '; Fixed radioless: no GPS device; position from lat/lon below'
  else
    lines << '; Fixed: no GPS device; position from lat/lon below'
  end
  lines << ''
  lines << '[general]'
  lines << ''
  lines << '; APRS-IS login'
  lines << "call = #{config[:call]}"
  lines << "password = #{config[:password]}"
  lines << "server = #{config[:server]}"
  lines << 'port = 14580'
  lines << "interval = #{config[:interval]}"
  lines << ''
  lines << '; Map appearance'
  lines << "comment = #{config[:comment]}"
  lines << "icontable = #{config[:icontable]}"
  lines << "icon = #{config[:icon]}"
  if config[:radioless]
    lines << '; Radioless node — no RF transmitter'
    lines << 'freq = 0.0'
    lines << 'tone = 0.0'
  else
    lines << "freq = #{config[:freq]}"
    lines << "tone = #{config[:tone]}"
  end
  lines << ''
  lines << '; PHG (encoded single digits — see script summary for decoded values)'
  lines << "; power=#{config[:power]} => #{phg_power_label(config[:power])}"
  lines << "; height=#{config[:height]} => #{phg_height_label(config[:height])}"
  lines << "; gain=#{config[:gain]} => #{phg_gain_label(config[:gain])}"
  lines << "; dir=#{config[:dir]} => #{phg_dir_label(config[:dir])}"
  lines << "power = #{config[:power]}"
  lines << "height = #{config[:height]}"
  lines << "gain = #{config[:gain]}"
  lines << "dir = #{config[:dir]}"
  lines << ''
  lines << '; Position'
  lines << "lat = #{format_decimal(config[:lat], LAT_LON_DECIMALS)}"
  lines << "lon = #{format_decimal(config[:lon], LAT_LON_DECIMALS)}"
  lines << "elev = #{format_decimal(config[:elev], ELEV_DECIMALS)} ; meters above sea level (NOT HAAT)"
  lines << ''

  if config[:mobile]
    lines << '; Native gpsd (if gpsd_host is set, comport is ignored)'
    lines << "gpsd_host = #{GPSD_HOST}"
    lines << "gpsd_port = #{GPSD_PORT}"
  end

  lines << ''
  lines << '#tryinclude "custom/gps.conf"'
  lines.join("\n") + "\n"
end

def print_config_summary(config)
  puts
  puts '===================================================='
  puts '              CONFIGURATION SUMMARY'
  puts '===================================================='
  puts "Mode:           #{config[:mode]}"
  puts "APRS-IS call:   #{config[:call]}"
  puts "APRS-IS pass:   #{MASKED_SECRET} (stored in gps.conf)"
  puts "Server:         #{config[:server]}:14580"
  puts "Beacon every:   #{config[:interval]} seconds"
  puts "Map comment:    #{config[:comment]}"
  if config[:radioless]
    puts 'RF:             none (radioless node)'
  else
    puts "RF display:     #{config[:freq]} MHz, tone #{config[:tone]}"
  end
  puts "Map symbol:     icontable=#{config[:icontable].inspect} icon=#{config[:icon].inspect}"
  puts
  if config[:mobile]
    puts 'Position:       live GPS when locked (fallback lat/lon if no fix):'
  else
    puts 'Position:       fixed lat/lon:'
  end
  puts "  lat = #{format_decimal(config[:lat], LAT_LON_DECIMALS)}  (#{LAT_LON_DECIMALS} decimal places)"
  puts "  lon = #{format_decimal(config[:lon], LAT_LON_DECIMALS)}  (#{LAT_LON_DECIMALS} decimal places)"
  puts "  elev = #{format_decimal(config[:elev], ELEV_DECIMALS)} m MSL  (#{ELEV_DECIMALS} decimal place, NOT HAAT)"
  puts
  puts 'PHG fields (what APRS maps will show from the encoded digits):'
  puts "  power  = #{config[:power]}  =>  #{phg_power_label(config[:power])}"
  puts "  height = #{config[:height]}  =>  #{phg_height_label(config[:height])}"
  puts "  gain   = #{config[:gain]}  =>  #{phg_gain_label(config[:gain])}"
  puts "  dir    = #{config[:dir]}  =>  #{phg_dir_label(config[:dir])}"
  puts
  if config[:mobile]
    puts "GPS:            native gpsd at #{GPSD_HOST}:#{GPSD_PORT}"
  else
    puts 'GPS:            none (fixed position only)'
  end
  puts '===================================================='
end

def hint_saytime_gpsd!
  weather_ini = '/etc/asterisk/local/weather.ini'
  return unless File.exist?(weather_ini)

  content = File.read(weather_ini)
  return if content.include?('location_source')

  puts "\nNote: saytime_weather_rb — add to #{weather_ini} under [weather] for GPS location:"
  puts '    location_source = gps'
  puts "    gpsd_host = #{GPSD_HOST}"
  puts "    gpsd_port = #{GPSD_PORT}"
end

def verify_installation!(mobile:)
  notes = []
  if mobile
    notes << 'gpsd.service is not active' unless system('systemctl', 'is-active', '--quiet', 'gpsd.service')
  end

  gps_status = `#{asterisk_binary} -rx 'gps show status' 2>/dev/null`
  if gps_status.include?('Locked')
    puts '[OK] Post-install: GPS locked in Asterisk.'
  elsif mobile && gps_status.include?('Unlocked')
    notes << 'GPS open via gpsd but no fix yet (allow time for satellite lock and clear sky)'
  elsif !mobile && gps_status.include?('default')
    puts '[OK] Post-install: using fixed default position (no GPS device).'
  end

  return if notes.empty?

  puts "\nPost-install notes:"
  notes.each { |note| puts "  - #{note}" }
end

abort 'ERROR: This script must be run as root (sudo).' if Process.uid != 0

require_asl3!

input = interactive_input

puts '===================================================='
puts '     ASL3 INTERACTIVE APRS CONFIGURATION TOOL'
puts '===================================================='
puts ''
puts 'Configures app_gps for APRS-IS position beacons.'
puts 'Choose fixed (repeater/base) or mobile (GPS-tracked) setup.'
puts ''

mode_key = ask_choice(
  input,
  'Station type:',
  %w[fixed mobile],
  default: 'fixed'
)
mobile = mode_key == 'mobile'
require_native_gpsd! if mobile
preset = PRESETS.fetch(mode_key)

puts
puts "Selected: #{mode_key} (#{mobile ? "live GPS via native gpsd at #{GPSD_HOST}:#{GPSD_PORT}" : 'fixed lat/lon, no GPS hardware'})"

base_callsign = ask(input, 'Enter your FCC callsign (e.g., W5GLE)').upcase
abort 'ERROR: Callsign cannot be blank.' if base_callsign.empty?

aprs_passcode = calculate_aprs_passcode(base_callsign)
puts "APRS-IS passcode for #{base_callsign}: #{MASKED_SECRET} (computed from callsign; stored in gps.conf)"

default_ssid = mobile ? '10' : '1'
ssid = ask(input, 'Enter APRS SSID suffix (-1 through -15)', default: default_ssid)
full_callsign = "#{base_callsign}-#{ssid}"

radioless = ask_yes_no(
  input,
  'Radioless node (no RF frequency or tone; hub, link, or GPS-only tracker)?',
  default: false
)

if radioless
  puts '  RF frequency and tone skipped; map comment will not include MHz/T fields.'
  rf_freq = ''
  rf_tone = '0.0'
  default_comment = mobile ? 'ASL3 Mobile Hub' : 'ASL3 Hub Node'
  user_comment = ask(input, 'Enter short map beacon comment', default: default_comment)
  map_comment = user_comment
else
  puts
  puts '--- RF frequency and tone (gps.conf: freq, tone) ---'
  rf_freq = ask_decimal(
    input,
    'Enter node RF frequency in MHz',
    places: FREQ_DECIMALS,
    example: '443.075',
    required: true
  )

  rf_tone = ask_decimal(
    input,
    'Enter CTCSS tone in Hz (0.0 for none)',
    places: TONE_DECIMALS,
    example: '103.5',
    default: '0.0'
  )
  user_comment = ask(input, 'Enter short map beacon comment', default: preset[:comment])
  map_comment = beacon_comment(user_comment, rf_freq, rf_tone)
end

server_key = ask_choice(
  input,
  'APRS-IS server region:',
  APRS_SERVERS.keys,
  default: 'rotate'
)
server = APRS_SERVERS.fetch(server_key)

interval_str = ask(
  input,
  'Beacon interval in seconds (mobile 60-120, infrastructure ~1200, fixed ~1800)',
  default: preset[:interval].to_s
)
interval = interval_str.to_i
abort 'ERROR: Beacon interval must be at least 30 seconds.' if interval < 30

icontable = ask(input, 'Icon table (/ = primary, \\ = alternate)', default: preset[:icontable])
icon = ask(input, 'Map icon character (see aprs.org/symbols.html)', default: preset[:icon])

power = ask_phg_digit(input, 'Power', PHG_POWER_WATTS, 'W', preset[:power], real_prompt: 'watts')
height = ask_phg_digit(input, 'Height', PHG_HEIGHT_FEET, 'ft HAAT', preset[:height], real_prompt: 'feet HAAT')
gain = ask_phg_digit(input, 'Gain', PHG_GAIN_DBI, 'dBi', preset[:gain], real_prompt: 'dBi')
dir = ask_phg_digit(input, 'Direction', PHG_DIR_DEGREES, 'bearing', preset[:dir], real_prompt: 'degrees (0=omni)')

default_elev = mobile ? '100' : '200'
elev = ask_elevation_meters(input, default: default_elev)

lat, lon = ask_coordinates(input, mobile: mobile)

gps_device = nil
if mobile
  gps_device = ask(input, 'USB GPS serial device for gpsd', default: '/dev/ttyACM0')
  warn_unless_gps_device!(gps_device)
end

config = {
  mode: mode_key,
  mobile: mobile,
  radioless: radioless,
  call: full_callsign,
  password: aprs_passcode,
  server: server,
  interval: interval,
  comment: map_comment,
  icontable: icontable,
  icon: icon,
  freq: radioless ? '0.0' : rf_freq,
  tone: radioless ? '0.0' : rf_tone,
  power: power,
  height: height,
  gain: gain,
  dir: dir,
  lat: lat,
  lon: lon,
  elev: elev
}

print_config_summary(config)

unless ask_yes_no(input, 'Write configuration and restart services?', default: true)
  puts 'Aborted — no changes written.'
  input.close unless input.equal?($stdin)
  exit 0
end

input.close unless input.equal?($stdin)

setup_mobile_gps!(gps_device) if mobile
remove_legacy_nmea_bridge! unless mobile

gps_conf = '/etc/asterisk/gps.conf'
if File.exist?(gps_conf)
  FileUtils.cp(gps_conf, "#{gps_conf}.bak")
  puts "Note: Existing gps.conf backed up to gps.conf.bak"
end
File.write(gps_conf, build_gps_conf(config))
puts '[OK] /etc/asterisk/gps.conf written.'

enable_app_gps!('/etc/asterisk/modules.conf')

puts "\n--- Restarting Asterisk ---"
run!('systemctl', 'restart', 'asterisk')

hint_saytime_gpsd! if mobile
verify_installation!(mobile: mobile)

puts "\n===================================================="
puts 'Configuration complete!'
puts '===================================================='
if mobile
  puts "Shared GPS: gpsd on #{GPSD_HOST}:#{GPSD_PORT} (saytime_weather_rb, SkywarnPlus-NG, cgps)"
  puts 'APRS: app_gps uses native gpsd_host / gpsd_port'
  puts ''
  puts '1. Check gpsd:     cgps -s'
  puts '2. Asterisk CLI:   gps show status'
else
  puts 'Fixed APRS: position from lat/lon in gps.conf (no GPS hardware)'
  puts '2. Asterisk CLI:   gps show status  (shows default position)'
end
puts "3. Map: https://aprs.fi/#!call=#{full_callsign}"
puts '   (Allow a few minutes for the first beacon.)'
puts '===================================================='

