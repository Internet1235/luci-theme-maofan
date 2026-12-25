'use strict';
import * as fs from 'fs';

// Wireless query helper supporting rpcd/ubus iwinfo, CLI iwinfo and MTWiFi.
// Automatically falls back to CLI on Wi-Fi 7 MLO (mld-*) devices where older
// rpcd-mod-iwinfo crashes with SIGSEGV (Issue #11).

function find_iwinfo_bin() {
	if (fs.access('/usr/bin/iwinfo', 'x')) return '/usr/bin/iwinfo';
	if (fs.access('/sbin/iwinfo', 'x')) return '/sbin/iwinfo';
	if (fs.access('/usr/sbin/iwinfo', 'x')) return '/usr/sbin/iwinfo';
	return null;
}

function run_cmd(cmd) {
	let p = fs.popen(cmd, 'r');
	if (p == null)
		return '';
	let out = '';
	while (true) {
		let chunk = p.read(65536);
		if (chunk == null) {
			if (fs.error() == 'Interrupted system call')
				continue;
			break;
		}
		if (!length(chunk))
			break;
		out += chunk;
		if (length(out) > 1048576)
			break;
	}
	p.close();
	return out;
}

function has_mld_interfaces() {
	if (length(fs.glob('/sys/class/net/mld-*') ?? []) > 0)
		return true;
	if (length(fs.glob('/sys/kernel/debug/ieee80211/mld-phy*') ?? []) > 0)
		return true;
	if (length(fs.glob('/sys/class/ieee80211/mld-phy*') ?? []) > 0)
		return true;
	return false;
}

function parse_cli_devices(text) {
	let devs = [];
	let seen = {};
	for (let line in split(text ?? '', '\n')) {
		let m = match(line, /^([A-Za-z0-9_.:-]+)\s+ESSID:/);
		if (m && !seen[m[1]]) {
			seen[m[1]] = true;
			push(devs, m[1]);
		}
	}
	return devs;
}

function parse_cli_info(text) {
	let r = {};
	for (let line in split(text ?? '', '\n')) {
		let essid = match(line, /ESSID:\s*"(.*)"/);
		if (essid) {
			r.ssid = essid[1];
			continue;
		}
		let ap = match(line, /Access Point:\s*([0-9A-Fa-f:]{17})/);
		if (ap) {
			r.bssid = ap[1];
			continue;
		}
		let mode = match(line, /Mode:\s*([A-Za-z0-9_-]+)/);
		if (mode)
			r.mode = mode[1];

		let ch = match(line, /Channel:\s*(\d+)\s*\(([0-9.]+)\s*GHz\)/);
		if (ch) {
			r.channel = +ch[1];
			r.frequency = int(+ch[2] * 1000 + 0.5);
		} else {
			let ch_only = match(line, /Channel:\s*(\d+)/);
			if (ch_only && r.channel == null)
				r.channel = +ch_only[1];
		}

		let htm = match(line, /HT Mode:\s*([A-Za-z0-9_+-]+)/);
		if (htm && htm[1] != 'unknown')
			r.htmode = htm[1];

		let enc = match(line, /Encryption:\s*(.+?)\s*$/);
		if (enc) {
			let desc = trim(enc[1]);
			let is_none = (lc(desc) == 'none' || lc(desc) == 'unknown');
			r.encryption = {
				enabled: !is_none,
				description: desc
			};
		}

		let htmodes = match(line, /HT modes:\s*(.+?)\s*$/);
		if (htmodes)
			r.htmodes = split(trim(htmodes[1]), /\s+/);
	}
	if (!r.htmode && type(r.htmodes) == 'array' && length(r.htmodes))
		r.htmode = r.htmodes[length(r.htmodes) - 1];
	return r;
}

function parse_cli_assoclist(text) {
	if (!text || index(text, 'No station connected') >= 0 || index(text, 'No information') >= 0)
		return [];
	let stations = [];
	let cur = null;

	function parse_rate_line(line) {
		let m = match(line, /(RX|TX):\s+([0-9.]+)\s+Mbit\/s(.*)$/);
		if (!m)
			return null;
		let rest = m[3] ?? '';
		let entry = {
			rate: int(+m[2] * 1000 + 0.5)
		};
		let mhz = match(rest, /(\d+)\s*MHz/);
		if (mhz) entry.mhz = +mhz[1];
		let nss = match(rest, /(\d+)\s+spatial\s+streams?/);
		if (nss) entry.nss = +nss[1];
		let up = uc(rest);
		if (index(up, 'EHT') >= 0) entry.eht = true;
		else if (index(up, 'HE-MCS') >= 0 || index(up, ' HE ') >= 0) entry.he = true;
		else if (index(up, 'VHT') >= 0) entry.vht = true;
		else if (index(up, 'MCS') >= 0 || index(up, 'HT') >= 0) entry.ht = true;
		return { dir: lc(m[1]), entry };
	}

	for (let line in split(text, '\n')) {
		let mm = match(line, /^([0-9a-fA-F:]{17})\s+(-?\d+)\s+dBm\s*\/\s*(-?\d+)\s+dBm/);
		if (mm) {
			cur = {
				mac: lc(mm[1]),
				signal: +mm[2],
				noise: +mm[3],
				connected_time: null,
				rx: {},
				tx: {}
			};
			push(stations, cur);
			continue;
		}
		if (!cur)
			continue;
		let parsed = parse_rate_line(line);
		if (parsed)
			cur[parsed.dir] = parsed.entry;
	}
	return stations;
}

function parse_hex_flags(s) {
	if (type(s) != 'string')
		return null;
	let t = lc(trim(s));
	if (substr(t, 0, 2) == '0x')
		t = substr(t, 2);
	if (!length(t) || !match(t, /^[0-9a-f]+$/))
		return null;
	let v = 0;
	for (let i = 0; i < length(t); i++) {
		let c = ord(t, i);
		v = v * 16 + (c >= 97 ? (c - 87) : (c - 48));
	}
	return v;
}

function is_netdev_up(dev) {
	let raw = fs.readfile('/sys/class/net/' + dev + '/flags');
	if (raw == null)
		return true; // Unknown/unavailable sysfs flags: keep original query behavior
	let fv = parse_hex_flags(raw);
	return fv == null ? true : ((fv & 1) != 0);
}

function parse_mtwifi_info(device, text, profile) {
	let ssid = match(text, /ESSID:"([^\n]*)"/);
	let freq = match(text, /Frequency[:=]\s*([0-9.]+)\s*GHz/);
	let channel = match(text, /Channel[:= ]+([0-9]+)/);
	let mhz = freq ? int(+freq[1] * 1000 + 0.5) : null;
	let number = channel ? +channel[1] : (profile?.channel || null);
	if (mhz == 2484) number = 14;
	else if (mhz >= 2412 && mhz <= 2472) number = int((mhz - 2407) / 5);
	else if (mhz >= 5005 && mhz < 5900) number = int((mhz - 5000) / 5);
	let auth = uc(profile?.auth ?? '');
	let wpa = [];
	if (match(auth, /WPA(PSK|$)/)) push(wpa, 1);
	if (match(auth, /WPA2/)) push(wpa, 2);
	if (match(auth, /WPA3|SAE/)) push(wpa, 3);
	return {
		mode: 'Master', ssid: ssid ? ssid[1] : profile?.ssid,
		encryption: length(wpa) ? { enabled: true, wpa } :
			(auth == 'OPEN' && profile?.cipher == 'NONE' ? { enabled: false } : null),
		frequency: mhz, channel: number,
		band: (mhz ? mhz >= 5000 : (number ? number > 14 : !!match(device, /^rai/))) ? '5 GHz' : '2.4 GHz'
	};
}

function mtwifi_profiles() {
	let raw = run_cmd(`lua - 2>/dev/null <<'MAOFAN_LUA'
local wifi = require('mtkwifi')
local ok, codec = pcall(require, 'luci.jsonc')
if not ok then codec = require('luci.json') end
local profiles = {}
for _, dev in ipairs(wifi.get_all_devs() or {}) do
    local loaded, cfg = pcall(wifi.load_profile, dev.profile)
    if loaded and cfg then
        for _, vif in ipairs(dev.vifs or {}) do
            local idx = tonumber(vif.vifidx)
            if idx and vif.vifname then
                local function token(value)
                    local pos = 0
                    for item in (tostring(value or '') .. ';'):gmatch('(.-);') do
                        pos = pos + 1
                        if pos == idx then return item end
                    end
                end
                profiles[vif.vifname] = {ssid=cfg['SSID' .. idx], channel=tonumber(cfg.Channel),
                    auth=token(cfg.AuthMode), cipher=token(cfg.EncrypType)}
            end
        end
    end
end
io.write(codec.stringify(profiles))
MAOFAN_LUA`);
	try { return json(raw); } catch (err) { return {}; }
}

function parse_mtwifi_fdb(text, ports) {
	let stations = {};
	for (let line in split(text, '\n')) {
		let row = match(trim(line), /^(\S+)\s+dev\s+(rai?\d+)(\s|$)/);
		let legacy = ports ? match(trim(line), /^(\d+)\s+(\S+)\s+no\s+/) : null;
		let device = legacy ? ports[legacy[1]] : row?.[2];
		if (!device || match(line, /\s(self|permanent|static|local|stale)(\s|$)/))
			continue;
		let mac = lc(legacy ? legacy[2] : row[1]);
		if (match(mac, /^[0-9a-f][02468ace](:[0-9a-f]{2}){5}$/) && mac != '00:00:00:00:00:00')
			stations[mac] = device;
	}
	return stations;
}

function mtwifi_stations(devices) {
	let text = run_cmd('bridge fdb show 2>/dev/null');
	if (length(text)) return parse_mtwifi_fdb(text);
	let bridges = {};
	for (let device in devices) {
		let path = '/sys/class/net/' + device;
		let master = match(fs.readlink(path + '/master') ?? '', /\/([A-Za-z0-9_.-]+)$/);
		let port = int(trim(fs.readfile(path + '/brport/port_no') ?? '0'), 0);
		if (!master || !(port > 0)) continue;
		if (!bridges[master[1]]) bridges[master[1]] = {};
		bridges[master[1]][port] = device;
	}
	let stations = {};
	for (let name in keys(bridges)) {
		let table = run_cmd('brctl showmacs ' + name + ' 2>/dev/null');
		let entries = parse_mtwifi_fdb(table, bridges[name]);
		for (let mac in keys(entries)) stations[mac] = entries[mac];
	}
	return stations;
}

function query_mtwifi() {
	let devices = [];
	for (let path in (fs.glob('/sys/class/net/ra*') ?? [])) {
		let name = match(path, /\/(rai?\d+)$/);
		if (name && trim(fs.readfile(path + '/operstate') ?? '') != 'down')
			push(devices, name[1]);
	}
	let list = [];
	if (!length(devices)) return { mode: 'mtwifi', list };
	let profiles = mtwifi_profiles();
	let stations = mtwifi_stations(devices);
	for (let device in devices) {
		let text = run_cmd('iwconfig ' + device + ' 2>/dev/null');
		let info = parse_mtwifi_info(device, text, profiles?.[device]);
		let assoc = [];
		for (let mac in keys(stations)) {
			if (stations[mac] == device) push(assoc, { mac, source: 'fdb' });
		}
		if (info.ssid || length(assoc)) push(list, { device, info, assoc });
	}
	return { mode: 'mtwifi', list };
}

function query_wireless(call_fn, cfg_mode) {
	let mode = lc(trim('' + (cfg_mode ?? 'auto')));
	if (mode == 'mtwifi') return query_mtwifi();
	if (mode != 'cli' && mode != 'ubus')
		mode = 'auto';

	let bin = find_iwinfo_bin();
	let use_cli = (mode == 'cli');
	if (mode == 'auto' && has_mld_interfaces() && bin)
		use_cli = true;

	let devices = [];
	if (use_cli && bin) {
		devices = parse_cli_devices(run_cmd(bin + ' 2>/dev/null'));
	} else {
		devices = call_fn('iwinfo', 'devices')?.devices ?? [];
		if (mode == 'auto' && bin) {
			for (let d in devices) {
				if (match(d, /^mld-/)) {
					use_cli = true;
					break;
				}
			}
		}
	}

	let out = [];
	for (let dev in devices) {
		if (type(dev) != 'string' || !match(dev, /^[A-Za-z0-9_.:-]{1,32}$/))
			continue;
		// Skip administratively down wireless interfaces (e.g. idle mtwifi ra1-3/apcli0)
		// to prevent kernel rt28xx_ap_ioctl() interface-is-down log spam (#47).
		if (!is_netdev_up(dev))
			continue;
		let info = {};
		let assoc = [];
		if (use_cli && bin) {
			info = parse_cli_info(run_cmd(bin + ' ' + dev + ' info 2>/dev/null'));
			assoc = parse_cli_assoclist(run_cmd(bin + ' ' + dev + ' assoclist 2>/dev/null'));
		} else {
			info = call_fn('iwinfo', 'info', { device: dev }) ?? {};
			assoc = call_fn('iwinfo', 'assoclist', { device: dev })?.results ?? [];
		}
		push(out, { device: dev, info, assoc });
	}
	if (mode == 'auto' && !length(out)) {
		let fallback = query_mtwifi();
		if (length(fallback.list)) return fallback;
	}
	return { mode: use_cli ? 'cli' : 'ubus', list: out };
}

export { has_mld_interfaces, parse_hex_flags, is_netdev_up, parse_cli_devices, parse_cli_info, parse_cli_assoclist, parse_mtwifi_info, parse_mtwifi_fdb, query_wireless };
