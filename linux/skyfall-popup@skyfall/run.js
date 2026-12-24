// One request on its way: Skyfall's own process, spoken to in lines of JSON.
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';

import {OwnDesktop} from './desktop.js';

const SKYFALL = `${GLib.get_home_dir()}/.local/bin/skyfall`;

export class Run {
    // It gets ready, and waits for `begin`. `goesOn`: whether the request will
    // be about the conversation so far.
    constructor(goesOn, isEarly = false) {
        this._heard = this._after = null;
        this.isAlive = true;
        this.goesOn = goesOn;
        const launcher = Gio.SubprocessLauncher.new(
            Gio.SubprocessFlags.STDIN_PIPE | Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_SILENCE);
        // In case it starts its own.
        launcher.setenv('SKYFALL_DESKTOP_SIZE', OwnDesktop.size, true);
        this._process = launcher.spawnv([SKYFALL, '--bar', ...isEarly ? ['--early'] : [], ...isEarly && goesOn ? ['--continue'] : []]);
        this._input = this._process.get_stdin_pipe();
        this._output = new Gio.DataInputStream({
            base_stream: this._process.get_stdout_pipe(), close_base_stream: true});
        this._queue = [];
        this._read();
    }

    // `heard` gets every event; the last one is {event: 'end', ...}, except
    // that {event: 'learned', ...} may still follow.
    begin(request, heard) {
        this._heard = this._after = heard;
        this.send({request, continue: this.goesOn});
    }

    // In order, and never waiting for the other side.
    send(message) {
        this._queue.push(new GLib.Bytes(new TextEncoder().encode(`${JSON.stringify(message)}\n`)));
        if (this._queue.length === 1)
            this._write();
    }

    _write() {
        this._input.write_bytes_async(this._queue[0], GLib.PRIORITY_DEFAULT, null, (stream, result) => {
            try {
                const left = this._queue[0].get_size() - stream.write_bytes_finish(result);
                if (left > 0)
                    this._queue[0] = this._queue[0].new_from_bytes(this._queue[0].get_size() - left, left);
                else
                    this._queue.shift();
            } catch {
                this._queue = [];
            }
            if (this._queue.length)
                this._write();
        });
    }

    _read() {
        this._output.read_line_async(GLib.PRIORITY_DEFAULT, null, (stream, result) => {
            let line = null;
            try {
                [line] = stream.read_line_finish_utf8(result);
            } catch {
                // As if it had ended.
            }
            if (line === null) {
                this.isAlive = false;
                this._end({event: 'end', how: 'stopped', text: ''});
                return;
            }
            try {
                const event = JSON.parse(line);
                if (event.event === 'end')
                    this._end(event);
                else if (event.event === 'learned')
                    this._after?.(event);
                else if (this._heard)
                    this._heard(event);
            } catch (error) {
                logError(error, 'Skyfall');
            }
            this._read();
        });
    }

    _end(event) {
        const heard = this._heard;
        this._heard = null;
        heard?.(event);
    }

    // At once, whatever it is doing.
    stop() {
        this._after = null;
        this._process.send_signal(15);
    }
}
