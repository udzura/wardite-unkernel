// Preload this file in the reference Node.js SDK to count kernel imports.
// Preserve JSPI wrapping so task switches and async polls can still suspend.
const fs = require("node:fs");
const { Suspending, instantiate, promising } = WebAssembly;
const suspended = new WeakMap();
const names = new WeakMap();
const trace = { count: {}, stats: {}, clocks: {}, exportsCalled: {}, calls: [] };

function increment(counts, key) {
  counts[key] = (counts[key] || 0) + 1;
}

WebAssembly.Suspending = new Proxy(Suspending, {
  construct(target, args) {
    const wrapper = new target(...args);
    suspended.set(wrapper, args[0]);
    return wrapper;
  },
});

function observe(module, name, callback) {
  const key = module + "." + name;
  return function (...args) {
    increment(trace.count, key);
    const result = callback(...args);
    if (trace.count[key] === 1) {
      trace.calls.push([key, args.map(String), String(result)]);
    }
    if (name === "clock_time_get") {
      increment(trace.clocks, args[0]);
    } else if (name === "wasm_switch_to") {
      increment(trace.stats, name + " new=" + args[2] + ",dead=" + args[3]);
    } else if (name === "fd_read") {
      increment(trace.stats, name + " fd=" + args[0]);
    } else if (name === "poll_oneoff") {
      increment(trace.stats, name + (result instanceof Promise ? " async" : " sync"));
    }
    return result;
  };
}

WebAssembly.instantiate = async function (mod, imports, ...args) {
  if (!imports?.unkernel) return instantiate(mod, imports, ...args);
  for (const { module, name, kind } of WebAssembly.Module.imports(mod)) {
    if (kind !== "function") continue;
    const fn = imports[module][name];
    const wrapped = observe(module, name, suspended.get(fn) || fn);
    imports[module][name] = suspended.has(fn) ? new Suspending(wrapped) : wrapped;
  }
  const instance = await instantiate(mod, imports, ...args);
  for (const [key, fn] of Object.entries(instance.exports)) {
    if (typeof fn === "function") names.set(fn, key);
  }
  return instance;
};

WebAssembly.promising = function (fn) {
  const invoke = promising(fn);
  return function (...args) {
    if (names.has(fn)) increment(trace.exportsCalled, names.get(fn));
    return invoke(...args);
  };
};

process.on("exit", () => {
  fs.writeFileSync(process.env.TRACE_OUT || "build/trace.json", JSON.stringify(trace, null, 2) + "\n");
});
