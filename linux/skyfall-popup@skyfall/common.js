// What the question and the bar have in common.
import Clutter from 'gi://Clutter';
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

export function clipped(text) {
    const all = [...text];
    return all.length <= LONGEST ? text
        : `${all.slice(0, LONGEST).join('')}… (${all.length - LONGEST} more characters, not shown)`;
}

export function label(text, styleClass) {
    const it = new St.Label({text: clipped(text), style_class: styleClass});
    it.clutter_text.set({
        line_wrap: true,
        line_wrap_mode: Pango.WrapMode.WORD_CHAR,
        ellipsize: Pango.EllipsizeMode.NONE,
    });
    return it;
}

export function shownKeys(accelerator) {
    return accelerator.replaceAll('<Control>', 'Ctrl+').replaceAll('<Alt>', 'Alt+').replaceAll('<Shift>', 'Shift+')
        .replaceAll('<Super>', 'Super+').replace(/[^+]+$/, key => key[0].toUpperCase() + key.slice(1));
}
