// ~/.config/skyfall/settings: KEY=value lines that the command reads as well.
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';

export const FILE = Gio.File.new_for_path(`${GLib.get_user_config_dir()}/skyfall/settings`);
// What it remembers between requests, for the person to read and change.
export const MEMORY = FILE.get_parent().get_child('memory');

function text() {
    try {
        return new TextDecoder().decode(FILE.load_contents(null)[1]);
    } catch {
        return '';
    }
}

export function get(key, otherwise) {
    const line = text().split('\n').findLast(it => it.startsWith(`${key}=`));
    return line?.slice(key.length + 1).trim().replace(/^(["'])(.*)\1$/, '$2') || otherwise;
}

export function set(key, value) {
    const lines = text().trimEnd().split('\n'), at = lines.findLastIndex(it => it.startsWith(`${key}=`));
    lines.splice(at < 0 ? lines.length : at, at < 0 ? 0 : 1, `${key}=${value}`);
    FILE.replace_contents(new TextEncoder().encode(`${lines.join('\n')}\n`),
        null, false, Gio.FileCreateFlags.PRIVATE, null);
}

// "ctrl+alt+space" -> "<Control><Alt>space"; null when it makes no sense.
export function accelerator(text) {
    const names = {ctrl: '<Control>', control: '<Control>', alt: '<Alt>', shift: '<Shift>', super: '<Super>', win: '<Super>'};
    const parts = text.toLowerCase().split('+').map(it => it.trim());
    const key = parts.pop();
    const modifiers = parts.map(it => names[it]);
    if (!/^([a-z0-9]|f\d{1,2}|space|tab|escape|return|insert|home|end|pause)$/.test(key) || modifiers.includes(undefined) || !modifiers.length)
        return null;
    return modifiers.join('') + (/^f\d/.test(key) ? key.toUpperCase()
        : {escape: 'Escape', return: 'Return', tab: 'Tab', insert: 'Insert', home: 'Home', end: 'End', pause: 'Pause'}[key] ?? key);
}
