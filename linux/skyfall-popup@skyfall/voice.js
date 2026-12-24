// Listening: the microphone is open from the key press to the end of what is
// said. listen.py turns it into words on this computer and keeps nothing.
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';

const COMMAND = ['/usr/bin/python3', '-I', `${GLib.get_home_dir()}/.local/lib/skyfall/listen.py`];

// For the model.
export const SPOKEN = ' (spoken: names and single words may be misheard)';

export class Voice {
    // `heard` gets {event: 'ready' | 'level' | 'partial' | 'text' | 'error', ...};
    // 'text' or 'error' comes last, and nothing at all after `drop`.
    constructor(heard, patience = 6) {
        this._heard = heard;
        this._process = Gio.Subprocess.new([...COMMAND, '--patience', `${patience}`],
            Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_SILENCE);
        this._output = new Gio.DataInputStream({
            base_stream: this._process.get_stdout_pipe(), close_base_stream: true});
        this._read();
    }

    _read() {
        this._output.read_line_async(GLib.PRIORITY_DEFAULT, null, (stream, result) => {
            let line = null;
            try {
                [line] = stream.read_line_finish_utf8(result);
            } catch {
                // As if it had ended.
            }
            const event = line === null ? {event: 'error', text: 'Listening ended by itself.'} : JSON.parse(line);
            const isLast = ['text', 'error'].includes(event.event), heard = this._heard;
            this._isReady = true;
            if (isLast)
                this._heard = null;
            heard?.(event);
            if (line !== null && !isLast)
                this._read();
        });
    }

    // That was all: write down what there is.
    finish() {
        if (this._isReady)
            this._process.send_signal(10);
        else
            this.drop();
        return this._isReady;
    }

    drop() {
        this._heard = null;
        this._process.send_signal(15);
    }
}

const CLEAR = /\b(yes|yeah|ya|yep|yup|do|go|confirm|approve|allow)\b/;
const AGREES = new RegExp(`^((${['yes', 'yeah', 'ya', 'yep', 'yup', 'ok', 'okay', 'alright', 'all right', 'sure', 'of course', 'absolutely', 'please',
    'thanks', 'thank you', 'fine', 'good', 'great', 'perfect', 'correct', 'right', 'sounds good', "that's", 'that is', 'you can', 'you may',
    '(do|send|delete|remove|move|replace|buy|book|press|click|close|save|submit|allow|approve|confirm) (it|that|this)',
    'go ahead', 'go for it', 'go on', 'confirm', 'confirmed', 'approve', 'approved'].join('|')})( |$))+$`);

// Only when all that was said agrees: "yes, but not that one" does not. When
// the microphone opened by itself, an "okay" may be meant for somebody else.
// Of 405 people who said "no", one was taken for a yes.
export function isYes(text, byItself = false) {
    return AGREES.test(plain(text)) && (!byItself || CLEAR.test(plain(text)));
}

// Said alone these end something.
export function isNo(text) {
    // A short "no" is sometimes written as one of another language.
    return /^(no|não|non|но|nah|nope|stop|cancel|don't|do not|stop it|no stop|stop that|cancel that)$/.test(plain(text));
}

export function isStop(text) {
    return /^(stop|cancel|stop it|no stop|stop stop|stop that|cancel that|abort)$/.test(plain(text));
}

export function isOneWord(text) { return !plain(text).includes(' '); }

function plain(text) { return text.toLowerCase().replace(/[^\p{L}\p{N}' ]/gu, '').trim().replace(/\s+/g, ' '); }
