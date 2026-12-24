// What the question and the bar have in common.
import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Meta from 'gi://Meta';
import Pango from 'gi://Pango';
import St from 'gi://St';

const LONGEST = 4000;

// The portal's keyboard and pointer have no device file. The helper's pointer
// has one, and says whose it is.
export function isPerson(device) {
    return !!device?.get_device_node() &&
        !device.get_device_name()?.startsWith('computer-use-linux');
}

const KEYS = [Clutter.EventType.KEY_PRESS, Clutter.EventType.KEY_RELEASE];
const PRESSES = [Clutter.EventType.BUTTON_PRESS, Clutter.EventType.BUTTON_RELEASE,
    Clutter.EventType.TOUCH_BEGIN, Clutter.EventType.TOUCH_END, Clutter.EventType.SCROLL];

// Skyfall can't use its own controls. Keys only count while it may be typing:
// input methods send theirs without a device, too.
export function onlyPerson(actor, isRunning) {
    actor.connect('captured-event', (_actor, event) => {
        const matters = PRESSES.includes(event.type()) || KEYS.includes(event.type()) && isRunning();
        return matters && !isPerson(event.get_source_device()) ? Clutter.EVENT_STOP : Clutter.EVENT_PROPAGATE;
    });
}

const MENUS = [Meta.WindowType.DROPDOWN_MENU, Meta.WindowType.POPUP_MENU, Meta.WindowType.COMBO];
let held = null;

// The keys go to `entry`. An open menu of an app would get them all the same,
// and Enter would choose something there, so then `panel` takes everything
// until `giveKeysBack`.
export function takeKeys(entry, panel) {
    if (!held && global.get_window_actors().some(it => it.visible && MENUS.includes(it.meta_window.get_window_type())))
        held = global.stage.grab(panel);
    entry.grab_key_focus();
}

export function giveKeysBack() {
    const grab = held;
    held = null;
    grab?.dismiss();
}

// Whether a click is beside `panel`, which gets it while it holds everything.
export function isBeside(panel, event) {
    const [x, y] = event.get_coords(), [left, top] = panel.get_transformed_position(), [width, height] = panel.get_transformed_size();
    return x < left || y < top || x > left + width || y > top + height;
}

export function clipped(text) {
    const all = [...text];
    return all.length <= LONGEST ? text
        : `${all.slice(0, LONGEST).join('')}… (${all.length - LONGEST} more characters, not shown)`;
}

export function label(text, styleClass) {
    const it = new St.Label({text: clipped(text), style_class: styleClass, x_align: Clutter.ActorAlign.START});
    it.clutter_text.set({
        line_wrap: true,
        line_wrap_mode: Pango.WrapMode.WORD_CHAR,
        ellipsize: Pango.EllipsizeMode.NONE,
    });
    return it;
}

// Models like to write Markdown. The common marks become what they mean.
const HEADING = /^#{1,6} +(.*?)#*$/gm, BULLET = /^( *)[-*+] +/gm, BOLD = /\*\*(\S(?:[^\n]*?\S)?)\*\*/g,
    CODE = /`([^`\n]+)`/g, LINK = /\[([^\]\n]+)\]\((https?:[^)\s]+)\)/g;

function tidy(text) { return text.trim().replace(/\n{3,}/g, '\n\n').replace(BULLET, '$1•  ').replace(LINK, '$1 ($2)'); }

export function unformatted(text) { return tidy(text).replace(HEADING, '$1').replace(BOLD, '$1').replace(CODE, '$1'); }

export function formatted(it, text) {
    it.clutter_text.set_markup(GLib.markup_escape_text(tidy(clipped(text)), -1)
        .replace(HEADING, '<b>$1</b>').replace(BOLD, '<b>$1</b>').replace(CODE, '<tt>$1</tt>'));
}

// The same marks in the panel, the line and the bar, see icons/.
const ICONS = Gio.File.new_for_uri(import.meta.url).get_parent().get_child('icons');

export function mark(icon, look) {
    if (icon.has_style_class_name(look))
        return;
    icon.gicon = new Gio.FileIcon({file: ICONS.get_child(`skyfall-${look}-symbolic.svg`)});
    icon.style_class = `${icon.style_class.split(' ')[0]} ${look}`;
}

// It grows out of the line, once. No motion when the person switched that off.
export function appear(actor) {
    actor.set_pivot_point(0.5, 0);
    actor.set({opacity: 0, scale_x: 0.97, scale_y: 0.9});
    actor.ease({opacity: 255, scale_x: 1, scale_y: 1, duration: 160, mode: Clutter.AnimationMode.EASE_OUT_CUBIC});
}

// Black, white and thicker lines when the person asked for more contrast.
export function followContrast(actor) {
    const settings = St.Settings.get();
    const update = () => actor[`${settings.high_contrast ? 'add' : 'remove'}_style_class_name`]('contrast');
    settings.connectObject('notify::high-contrast', update, actor);
    update();
}

// The field with its buttons inside, and one ring around all of it.
export function field(entry, ...buttons) {
    const box = new St.BoxLayout({style_class: 'skyfall-field'});
    for (const it of [entry, ...buttons])
        box.add_child(it);
    entry.clutter_text.connect('key-focus-in', () => box.add_style_pseudo_class('focus'));
    entry.clutter_text.connect('key-focus-out', () => box.remove_style_pseudo_class('focus'));
    return box;
}

// The small print: what the keys do, or how loud the microphone hears you.
export class Hint {
    constructor() {
        this.actor = new St.BoxLayout({style_class: 'skyfall-hint', visible: false});
        this._meter = new St.BoxLayout({style_class: 'skyfall-meter', visible: false, y_align: Clutter.ActorAlign.CENTER});
        this._levels = Array(9).fill(0);
        for (const _ of this._levels)
            this._meter.add_child(new St.Widget({style_class: 'skyfall-meter-bar', y_align: Clutter.ActorAlign.CENTER}));
        this._label = label('', '');
        this._label.x_expand = true;
        this.actor.add_child(this._meter);
        this.actor.add_child(this._label);
    }

    // `level` is 0 to 1 while it listens. The newest is at the end.
    set(text, level = null) {
        this._label.text = text ?? '';
        this.actor.visible = !!text;
        this._meter.visible = level !== null;
        this._levels = level === null ? this._levels.fill(0) : [...this._levels.slice(1), level];
        const least = 3 * St.ThemeContext.get_for_stage(global.stage).scale_factor;
        this._meter.get_children().forEach((bar, i) =>
            bar.set_height(Math.max(least, Math.round(this._levels[i] * this._meter.height))));
    }
}

export function shownKeys(accelerator) {
    return accelerator.replaceAll('<Control>', 'Ctrl+').replaceAll('<Alt>', 'Alt+').replaceAll('<Shift>', 'Shift+')
        .replaceAll('<Super>', 'Super+').replace(/[^+]+$/, key => key[0].toUpperCase() + key.slice(1));
}
