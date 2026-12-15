// The SDK's portable SQLite database (`@earendil-works/chord/sqlite`) over the device's own
// SQLite. Each statement is a host call that runs on this conversation's own connection, on a
// thread of its own in Swift, so waiting for another conversation's write never holds JavaScript.
// Operations run in call order; a transaction holds the connection until it settles.

// Blobs and big integers do not survive JSON as they are.
const encode = value => typeof value === 'bigint' ? { bigint: String(value) }
  : value instanceof Uint8Array ? { bytes: Array.from(value) } : value;
const decode = row => {
  if (!row) return row;
  for (const [key, value] of Object.entries(row)) if (value && typeof value === 'object') row[key] = new Uint8Array(value.bytes);
  return row;
};

class Executor {
  constructor(call) { this.call = call; }
  exec(sql) { return this.operation('exec', sql, []).then(() => undefined); }
  run(sql, ...params) { return this.operation('run', sql, params).then(() => undefined); }
  runCounted(sql, ...params) { return this.operation('runCounted', sql, params); }
  get(sql, ...params) { return this.operation('get', sql, params).then(row => decode(row ?? undefined)); }
  all(sql, ...params) { return this.operation('all', sql, params).then(rows => rows.map(decode)); }
  statement(operation, sql, params) { return this.call({ operation, sql, params: params.map(encode) }); }
}

class Transaction extends Executor {
  constructor(call, scope) { super(call); this.scope = scope; }
  async operation(operation, sql, params) {
    if (!this.scope.active) throw new Error('SQLite transaction handle is no longer active');
    return this.statement(operation, sql, params);
  }
}

export class HostDatabase extends Executor {
  tail = Promise.resolve();
  closed = false;
  /** `call` runs one statement request on the conversation's connection and resolves with its result. */
  constructor(call) { super(call); }
  serial(operation) {
    const result = this.tail.then(operation);
    this.tail = result.then(() => {}, () => {});
    return result;
  }
  operation(operation, sql, params) {
    return this.serial(() => {
      if (this.closed) throw new Error('The SQLite database is closed');
      return this.statement(operation, sql, params);
    });
  }
  transaction(callback) {
    return this.serial(async () => {
      if (this.closed) throw new Error('The SQLite database is closed');
      await this.statement('exec', 'BEGIN IMMEDIATE', []);
      const scope = { active: true };
      try {
        const result = await callback(new Transaction(this.call, scope));
        scope.active = false;
        await this.statement('exec', 'COMMIT', []);
        return result;
      } catch (error) {
        scope.active = false;
        try { await this.statement('exec', 'ROLLBACK', []); }
        catch (rollback) { throw new AggregateError([error, rollback], 'SQLite transaction failed and rollback failed'); }
        throw error;
      }
    });
  }
  // The connection is the host's, closed with the conversation.
  close() { return this.serial(() => { this.closed = true; }); }
}
