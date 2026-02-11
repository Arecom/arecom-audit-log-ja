/**
 * arecom-audit-log: Log file write module (JavaScript)
 *
 * Responsibilities:
 * - Buffer log lines from server.lua
 * - Efficient file writes using batching
 * - Daily log file rotation
 *
 * Log output path: logs/inventory_YYYY-MM-DD.log
 *
 * Called from server.lua via exports.<resource_name>:appendLine()
 */
const fs = require('fs');
const path = require('path');

const resourceName = GetCurrentResourceName();
const resourcePath = GetResourcePath(resourceName);
const logsDir = path.join(resourcePath, 'logs');

const FLUSH_INTERVAL_MS = Math.max(50, parseInt(GetConvar('arecom_auditlog_flush_ms', '400'), 10) || 400);
const MAX_BATCH_LINES = Math.max(1, parseInt(GetConvar('arecom_auditlog_max_lines', '200'), 10) || 200);
const MAX_BUFFER_BYTES = Math.max(1024, parseInt(GetConvar('arecom_auditlog_max_bytes', '65536'), 10) || 65536);

let currentDateKey = null;
let currentFilePath = null;
let currentStream = null;
let queue = [];
let bufferBytes = 0;
let isFlushing = false;

function ensureLogDir() {
    fs.mkdirSync(logsDir, { recursive: true });
}

function getDateKey(date = new Date()) {
    const year = String(date.getFullYear());
    const month = String(date.getMonth() + 1).padStart(2, '0');
    const day = String(date.getDate()).padStart(2, '0');

    return `${year}-${month}-${day}`;
}

function closeStream() {
    if (currentStream) {
        currentStream.end();
        currentStream = null;
    }
}

function ensureStreamForDate(dateKey) {
    if (dateKey === currentDateKey && currentStream) {
        return;
    }

    closeStream();
    ensureLogDir();

    currentDateKey = dateKey;
    currentFilePath = path.join(logsDir, `inventory_${dateKey}.log`);
    currentStream = fs.createWriteStream(currentFilePath, { flags: 'a', encoding: 'utf8' });
    currentStream.on('error', (err) => {
        console.error(`[${resourceName}] failed to write log:`, err);
        closeStream();
    });
}

function flushQueue(force) {
    if (isFlushing || queue.length === 0) {
        return;
    }

    isFlushing = true;

    const lines = queue;
    queue = [];
    bufferBytes = 0;

    ensureStreamForDate(getDateKey());

    if (!currentStream) {
        isFlushing = false;
        return;
    }

    const data = `${lines.join('\n')}\n`;
    currentStream.write(data, 'utf8', () => {
        isFlushing = false;
        if (force && queue.length > 0) {
            flushQueue(true);
        }
    });
}

function appendLine(line) {
    if (typeof line !== 'string' || line.length === 0) {
        return;
    }

    const cleaned = line.replace(/[\r\n]+/g, ' ');
    queue.push(cleaned);
    bufferBytes += Buffer.byteLength(cleaned, 'utf8') + 1;

    if (queue.length >= MAX_BATCH_LINES || bufferBytes >= MAX_BUFFER_BYTES) {
        flushQueue(true);
    }
}

const flushTimer = setInterval(() => flushQueue(false), FLUSH_INTERVAL_MS);

on('onResourceStop', (name) => {
    if (name !== resourceName) {
        return;
    }

    clearInterval(flushTimer);
    flushQueue(true);
    closeStream();
});

ensureStreamForDate(getDateKey());

exports('appendLine', appendLine);
