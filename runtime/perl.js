/*
 * Perl-in-the-browser stdlib for lyn-perl (.lynp).
 * Parsed by runtime/build.mjs into runtime/dist/perl.json so pages ship ONLY the Perl functions they actually call.
 */
(({ php, global }) => {
  // A hash: a plain object (its prototype Object.prototype or null). A DOM element, an event, a Date, a Set... is
  // not data: it is compared by identity and passed through untouched.
  function isHash(v) {
    if (v === null || typeof v !== 'object' || Array.isArray(v)) return false;
    const p = Object.getPrototypeOf(v);
    return p === null || Object.getPrototypeOf(p) === null;
  }
  // The z-index store the page's bundles share. Only a plain object is one: an element with id="__lynZ" is
  // window.__lynZ too, until something is assigned there
  function zStore() {
    const z = global.__lynZ;
    return z && Object.getPrototypeOf(z) === Object.prototype ? z : (global.__lynZ = {});
  }
  // A reference (an array, a hash, any other object or a function), unwrapped from state's proxy
  function refOf(v) {
    return v !== null && (typeof v === 'object' || typeof v === 'function') ? php.raw(v) : null;
  }
  // A value as Perl reads it as a string: undef is "", a number as Perl writes it (php.strval: "0.3" for
  // 0.1 + 0.2, "1e+20"), a JSON true/false (JSON::PP::Boolean on the server) "1"/"0"
  function toStr(v) {
    if (typeof v === 'string') return v;
    if (v === null || v === undefined) return '';
    if (typeof v === 'boolean') return v ? '1' : '0';
    if (typeof v === 'number') return php.strval(v);
    return String(v);
  }
  // A value as Perl reads it as a number: a string's leading number ("10abc" is 10, " 12 " is 12, "abc" and "0x10"
  // are 0, "inf"/"nan" are Inf/NaN), undef 0, an array its length and a hash its key count (what @{...} and %{...}
  // give in scalar context; the compiler drops their sigils)
  function numPrefix(s) {
    return /^\s*([+-]?)\s*(inf(?:inity)?|nan|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)/i.exec(s);
  }
  function toNum(v) {
    if (typeof v === 'number') return v;
    if (v === null || v === undefined || v === false) return 0;
    if (v === true) return 1;
    if (typeof v === 'string') {
      const m = numPrefix(v);
      if (!m) return 0;
      const body = m[2].toLowerCase();
      const n = body[0] === 'i' ? Infinity : body[0] === 'n' ? NaN : Number(m[2]);
      return m[1] === '-' ? -n : n;
    }
    if (Array.isArray(v)) return v.length;
    if (isHash(v)) return Object.keys(v).length;
    return NaN; // (another object: not a number)
  }
  /** Perl's cmp: by code point, as Perl compares strings (JS's < compares UTF-16 units). */
  function strCmp(a, b) {
    if (a === b) return 0;
    const x = Array.from(a);
    const y = Array.from(b);
    const n = Math.min(x.length, y.length);
    for (let i = 0; i < n; i++) {
      if (x[i] !== y[i]) return x[i].codePointAt(0) < y[i].codePointAt(0) ? -1 : 1;
    }
    return x.length < y.length ? -1 : x.length > y.length ? 1 : 0;
  }
  // A string's characters as Perl counts them: code points (a JS string's units are UTF-16 halves)
  function cpsOf(t) {
    return /[\uD800-\uDFFF]/.test(t) ? Array.from(t) : null;
  }
  // The exact decimal value of a finite double x >= 0, as [integer part (a BigInt), fraction digits] (C's printf
  // rounds this value, not the shortest one JS prints)
  function exactParts(x) {
    const dv = new DataView(new ArrayBuffer(8));
    dv.setFloat64(0, x);
    const hi = dv.getUint32(0);
    const expBits = (hi >>> 20) & 0x7ff;
    let mant = (BigInt(hi & 0xfffff) << 32n) | BigInt(dv.getUint32(4));
    let e = -1074;
    if (expBits !== 0) {
      mant |= 1n << 52n;
      e = expBits - 1075;
    }
    if (e >= 0) return [mant << BigInt(e), ''];
    const k = -e;
    const s = (mant * 5n ** BigInt(k)).toString().padStart(k + 1, '0');
    return [BigInt(s.slice(0, s.length - k)), s.slice(s.length - k).replace(/0+$/, '')];
  }
  // Whether digits cut at a point round up: above half, or exactly half and the kept digits odd (round half to even)
  function roundsUp(rest, lastKept) {
    const r = rest.replace(/0+$/, '');
    if (r === '' || r[0] < '5') return false;
    return r[0] > '5' || r.length > 1 || lastKept % 2 === 1;
  }
  // x >= 0 with prec digits after the point, as %.Nf gives it
  function fixedOf(x, prec) {
    const [ip, frac] = exactParts(x);
    const ints = ip.toString();
    if (frac.length <= prec) return ints + (prec ? '.' + frac.padEnd(prec, '0') : '');
    let n = BigInt(ints + frac.slice(0, prec));
    if (roundsUp(frac.slice(prec), Number(n % 10n))) n += 1n;
    const s = n.toString().padStart(prec + 1, '0');
    return prec ? s.slice(0, -prec) + '.' + s.slice(-prec) : s;
  }
  // x >= 0 to p significant digits: [digits, exponent of the first one]
  function sigOf(x, p) {
    if (x === 0) return ['0'.repeat(p), 0];
    const [ip, frac] = exactParts(x);
    let all;
    let exp;
    if (ip > 0n) {
      const ints = ip.toString();
      all = ints + frac;
      exp = ints.length - 1;
    } else {
      const z = /^0*/.exec(frac)[0].length;
      all = frac.slice(z);
      exp = -(z + 1);
    }
    let keep = all.slice(0, p).padEnd(p, '0');
    if (roundsUp(all.slice(p), Number(keep[p - 1]))) {
      const up = (BigInt(keep) + 1n).toString();
      if (up.length > p) {
        keep = up.slice(0, p);
        exp++;
      } else keep = up;
    }
    return [keep, exp];
  }
  // x >= 0 as %e gives it (prec digits after the point)
  function expOf(x, prec, upper) {
    const [d, e] = sigOf(x, prec + 1);
    const m = prec ? d[0] + '.' + d.slice(1) : d;
    return m + (upper ? 'E' : 'e') + (e < 0 ? '-' : '+') + String(Math.abs(e)).padStart(2, '0');
  }
  // x >= 0 as %g gives it
  function genOf(x, prec, alt, upper) {
    const p = prec === 0 ? 1 : prec;
    const e = x === 0 ? 0 : sigOf(x, p)[1];
    let s = e < -4 || e >= p ? expOf(x, p - 1, upper) : fixedOf(x, p - 1 - e);
    if (!alt && s.includes('.')) s = s.replace(/\.?0+(?=[eE]|$)/, '');
    else if (alt && !s.includes('.')) s = s.replace(/(?=[eE]|$)/, '.');
    return s;
  }
  // The integer Perl's %d/%u/%x... formats: the number's integer part, exactly (a BigInt)
  function intOf(n) {
    return BigInt(Math.trunc(n));
  }
  // Perl's ++ on a string: "az" -> "ba", "Zz" -> "AAa", "a9" -> "b0"
  function strInc(s) {
    const a = s.split('');
    let i = a.length - 1;
    for (; i >= 0; i--) {
      const c = a[i];
      if (c === 'z') a[i] = 'a';
      else if (c === 'Z') a[i] = 'A';
      else if (c === '9') a[i] = '0';
      else {
        a[i] = String.fromCharCode(c.charCodeAt(0) + 1);
        return a.join('');
      }
    }
    const f = s[0];
    return (f >= '0' && f <= '9' ? '1' : f >= 'a' && f <= 'z' ? 'a' : 'A') + a.join('');
  }
  // A character's titlecase, as Perl's ucfirst gives it (ǆ is ǅ, ß is Ss; JS has only uppercase)
  function titleOf(c) {
    const cp = c.codePointAt(0);
    if (cp >= 0x1c4 && cp <= 0x1cc) return String.fromCharCode(cp - ((cp - 0x1c4) % 3) + 1);
    if (cp >= 0x1f1 && cp <= 0x1f3) return 'ǲ';
    if (cp >= 0x10d0 && cp <= 0x10ff && cp !== 0x10fb && cp !== 0x10fc) return c;
    if (cp >= 0x1f80 && cp <= 0x1faf) return String.fromCharCode(cp | 8);
    const t = {
      'ß': 'Ss', 'և': 'Եւ', 'ᾲ': 'Ὰͅ', 'ᾳ': 'ᾼ', 'ᾴ': 'Άͅ',
      'ᾷ': 'ᾼ͂', 'ῂ': 'Ὴͅ', 'ῃ': 'ῌ', 'ῄ': 'Ήͅ',
      'ῇ': 'ῌ͂', 'ῲ': 'Ὼͅ', 'ῳ': 'ῼ', 'ῴ': 'Ώͅ',
      'ῷ': 'ῼ͂', 'ﬀ': 'Ff', 'ﬁ': 'Fi', 'ﬂ': 'Fl', 'ﬃ': 'Ffi', 'ﬄ': 'Ffl',
      'ﬅ': 'St', 'ﬆ': 'St', 'ﬓ': 'Մն', 'ﬔ': 'Մե', 'ﬕ': 'Մի',
      'ﬖ': 'Վն', 'ﬗ': 'Մխ'
    }[c];
    return t !== undefined || cp === 0x1fbc || cp === 0x1fcc || cp === 0x1ffc ? (t ?? c) : c.toUpperCase();
  }
  // The captures of the last successful match ($&, $1, $2...): shared by the page's bundles, as Perl's are global
  function lastMatch(m) {
    if (m !== undefined) global.__lynMatch = m;
    return global.__lynMatch || null;
  }
  function looksNum(v) {
    return (typeof v === 'number' && Number.isFinite(v)) || (typeof v === 'string' && /^\s*-?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\s*$/.test(v));
  }

  const pl = {
    truthy(v) {
      return v !== false && v !== null && v !== undefined && v !== '' && v !== 0 && v !== '0';
    },
    str(v) {
      return toStr(v);
    },
    num(v) {
      return toNum(v);
    },
    // `$a || $b` / `or`: tv(a) ?? b. a when it's true (never undef then), otherwise null, so b is evaluated only then
    tv(v) {
      return pl.truthy(v) ? v : null;
    },
    // `$a && $b` / `and`: (fv(a) ?? { v: b }).v. a when it's false (boxed: it may be undef), otherwise null
    fv(v) {
      return pl.truthy(v) ? null : { v };
    },
    // `==`: two references are equal when they are the same one (Perl compares their addresses: a DOM element, an
    // event, a hash...), anything else by number
    neq(a, b) {
      const x = refOf(a);
      const y = refOf(b);
      if (x !== null || y !== null) return x === y;
      return toNum(a) === toNum(b);
    },
    // `eq`: the same for strings (a reference's string is its address)
    seq(a, b) {
      const x = refOf(a);
      const y = refOf(b);
      if (x !== null || y !== null) return x === y;
      return toStr(a) === toStr(b);
    },
    // `<=>`: -1, 0 or 1, undef when either side is NaN
    ncmp(a, b) {
      const x = toNum(a);
      const y = toNum(b);
      if (Number.isNaN(x) || Number.isNaN(y)) return null;
      return x < y ? -1 : x > y ? 1 : 0;
    },
    // `cmp`, and `lt`/`gt`/`le`/`ge` through it
    scmp(a, b) {
      return strCmp(toStr(a), toStr(b));
    },
    div(a, b) {
      const y = toNum(b);
      if (y === 0) throw new Error('Illegal division by zero');
      return toNum(a) / y;
    },
    // `%`: on the operands' integer parts, with the sign of the right one (-7 % 3 is 2)
    mod(a, b) {
      const x = Math.trunc(toNum(a));
      const y = Math.trunc(toNum(b));
      if (y === 0) throw new Error('Illegal modulus zero');
      const r = x % y;
      return r !== 0 && (r < 0) !== (y < 0) ? r + y : r;
    },
    // `x`: the string repeated (none for a count below 1)
    rep(s, n) {
      const c = Math.trunc(toNum(n));
      return c > 0 ? toStr(s).repeat(c) : '';
    },
    // unary minus: a number negated; a string starting with a letter gets a "-" ("-foo"), one starting with "-" a "+"
    neg(v) {
      if (typeof v === 'string' && v !== '') {
        if (/^[A-Za-z_]/.test(v)) return '-' + v;
        if (v[0] === '-' && !numPrefix(v)) return '+' + v.slice(1);
      }
      return -toNum(v);
    },
    // `$a->[$i]`: Perl's index (its integer part; negative counts from the end)
    at(arr, i) {
      if (!Array.isArray(arr)) return arr !== null && arr !== undefined ? (arr[pl.pk(i)] ?? null) : null;
      let n = Math.trunc(toNum(i));
      if (n < 0) n += arr.length;
      return n >= 0 && n < arr.length ? (arr[n] ?? null) : null;
    },
    // `$a->[$i] = ...`: the index to write
    ix(arr, i) {
      let n = Math.trunc(toNum(i));
      if (n < 0 && Array.isArray(arr)) n += arr.length;
      if (n < 0) throw new Error('Modification of non-creatable array value attempted, subscript ' + n);
      return n;
    },
    // The hash or the array that `$h->{k} = ...` and `$a->[i] = ...` write into. The browser's own objects
    // (`$e->{target}{value} = ''`) take keys as well.
    hv(h) {
      if (h !== null && typeof h === 'object' && !Array.isArray(h)) return h;
      if (Array.isArray(h)) throw new Error('Not a HASH reference: {key} = ... needs a hash, and this is an array: write ->[0] = ..., or push');
      throw new Error((h === null || h === undefined ? "Can't use an undefined value as a HASH reference: make it {} first" : 'Can\'t use string ("' + toStr(h) + '") as a HASH ref'));
    },
    av(a) {
      if (Array.isArray(a) || (a !== null && typeof a === 'object' && !isHash(a))) return a;
      if (isHash(a)) throw new Error('Not an ARRAY reference: [index] = ... needs an array, and this is a hash: write ->{key} = ...');
      throw new Error((a === null || a === undefined ? "Can't use an undefined value as an ARRAY reference: make it [] first" : 'Can\'t use string ("' + toStr(a) + '") as an ARRAY ref'));
    },
    defined(v) {
      return v !== null && v !== undefined ? 1 : '';
    },
    // A hash key: the string Perl makes of it (undef "", 0.1 + 0.2 "0.3"); '__proto__', 'constructor' and
    // 'prototype' are prefixed, so a key from data never reaches Object.prototype
    pk(k) {
      const s = toStr(k);
      return s === '__proto__' || s === 'constructor' || s === 'prototype' ? '\u0000' + s : s;
    },
    ref(v) {
      if (Array.isArray(v)) return 'ARRAY';
      if (v !== null && typeof v === 'object') return 'HASH';
      if (typeof v === 'function') return 'CODE';
      return '';
    },
    uc(s) {
      return toStr(s).toUpperCase();
    },
    // (a final sigma too is σ: Perl's lc has no context)
    lc(s) {
      return toStr(s).split('\u03a3').map((x) => x.toLowerCase()).join('\u03c3');
    },
    // The first character's titlecase (Perl's ucfirst: ǆ is ǅ)
    ucfirst(s) {
      const t = toStr(s);
      if (t === '') return '';
      const c = String.fromCodePoint(t.codePointAt(0));
      return titleOf(c) + t.slice(c.length);
    },
    lcfirst(s) {
      const t = toStr(s);
      if (t === '') return '';
      const c = String.fromCodePoint(t.codePointAt(0));
      return pl.lc(c) + t.slice(c.length);
    },
    trim(s) {
      return toStr(s).trim();
    },
    chomp(s) {
      return toStr(s).replace(/(?:\r\n|\r|\n)$/, '');
    },
    // In characters (code points, as Perl counts them); undef for undef
    length(s) {
      if (s === null || s === undefined) return null;
      const t = toStr(s);
      const a = cpsOf(t);
      return a ? a.length : t.length;
    },
    // Offsets and lengths in characters; a negative offset counts from the end, a negative length leaves that many
    // off the end; an offset past the end is undef
    substr(s, offset, len) {
      const t = toStr(s);
      const a = cpsOf(t) || t;
      const n = a.length;
      let i = Math.trunc(toNum(offset));
      if (i < 0) i += n;
      const l = len === undefined || len === null ? null : Math.trunc(toNum(len));
      let end = l === null ? n : l < 0 ? n + l : Math.min(n, i + l);
      if (i > n || (i < 0 && end < 0)) return null;
      if (i < 0) i = 0;
      if (end < i) end = i;
      return typeof a === 'string' ? a.slice(i, end) : a.slice(i, end).join('');
    },
    // Positions in characters; -1 when not found
    index(s, sub, pos) {
      const t = toStr(s);
      const u = toStr(sub);
      const a = cpsOf(t);
      const n = a ? a.length : t.length;
      let p = pos === undefined || pos === null ? 0 : Math.trunc(toNum(pos));
      p = Math.min(Math.max(p, 0), n);
      if (!a) return t.indexOf(u, p);
      const at = t.indexOf(u, a.slice(0, p).join('').length);
      return at < 0 ? -1 : Array.from(t.slice(0, at)).length;
    },
    rindex(s, sub, pos) {
      const t = toStr(s);
      const u = toStr(sub);
      const a = cpsOf(t);
      const n = a ? a.length : t.length;
      let p = pos === undefined || pos === null ? n : Math.trunc(toNum(pos));
      p = Math.min(Math.max(p, 0), n);
      if (!a) return t.lastIndexOf(u, p);
      const at = t.lastIndexOf(u, a.slice(0, p).join('').length);
      return at < 0 ? -1 : Array.from(t.slice(0, at)).length;
    },
    join(sep, ...items) {
      const flat = [];
      for (const it of items) {
        if (Array.isArray(it)) flat.push(...it);
        else flat.push(it);
      }
      return flat.map(toStr).join(toStr(sep));
    },
    // Perl's split: the pattern is a regex (a string is one too; ' ' splits on whitespace, leading whitespace
    // dropped), captures are fields, an empty string gives no fields, and trailing empty fields are dropped unless
    // limit is negative. An empty pattern splits into characters (code points).
    split(sep, s, limit) {
      const t = toStr(s);
      const lim = limit === undefined || limit === null ? 0 : Math.trunc(toNum(limit));
      if (t === '') return [];
      let str = t;
      let re;
      if (sep === ' ') {
        str = t.replace(/^\s+/, '');
        re = /\s+/g;
      } else if (Object.prototype.toString.call(sep) === '[object RegExp]') {
        re = new RegExp(sep.source, sep.flags.replace('g', '') + 'g');
      } else {
        re = new RegExp(toStr(sep), 'g');
      }
      const out = [];
      let field = 0;
      let from = 0;
      let splits = 0;
      while (lim <= 0 || splits < lim - 1) {
        re.lastIndex = from;
        const m = re.exec(str);
        if (!m) break;
        if (m[0] === '') {
          if (m.index >= str.length) break;
          if (m.index === field) {
            const c = str.codePointAt(m.index);
            from = m.index + (c > 0xffff ? 2 : 1);
            continue;
          }
        }
        out.push(str.slice(field, m.index));
        for (let i = 1; i < m.length; i++) out.push(m[i] === undefined ? null : m[i]);
        splits++;
        field = from = m.index + m[0].length;
      }
      out.push(str.slice(field));
      if (lim === 0) while (out.length && (out[out.length - 1] === '' || out[out.length - 1] === null)) out.pop();
      return out;
    },
    // Perl's sprintf: flags (-+ 0#), width, .precision, * and *N$, %N$ arguments, and %c %s %d %i %u %o %x %X %b
    // %B %e %E %f %F %g %G %%. Numbers are formatted from their exact value, half-way cases to even, as C's printf.
    // A conversion Perl has not is written as it is.
    sprintf(fmt, ...args) {
      let next = 0;
      const arg = (pos) => {
        const i = pos ? pos - 1 : next++;
        return i < args.length ? args[i] : null;
      };
      const pad = (body, sign, prefix, width, left, zero) => {
        const len = Array.from(sign + prefix + body).length;
        if (len >= width) return sign + prefix + body;
        const fill = width - len;
        if (left) return sign + prefix + body + ' '.repeat(fill);
        if (zero) return sign + prefix + '0'.repeat(fill) + body;
        return ' '.repeat(fill) + sign + prefix + body;
      };
      const re = /%(?:(\d+)\$)?([-+ 0#]*)(\*(?:\d+\$)?|\d+)?(?:\.(\*(?:\d+\$)?|\d*))?([csdiuoxXbBeEfFgG%])/g;
      return toStr(fmt).replace(re, (all, pos, flags, w, p, conv) => {
        if (conv === '%') return all === '%%' ? '%' : all;
        const starOf = (x) => {
          const m = /^\*(\d+)\$$/.exec(x);
          return Math.trunc(toNum(arg(m ? Number(m[1]) : 0)));
        };
        let width = w === undefined ? 0 : w[0] === '*' ? starOf(w) : Number(w);
        let left = flags.includes('-');
        if (width < 0) {
          left = true;
          width = -width;
        }
        let prec = p === undefined ? null : p[0] === '*' ? starOf(p) : Number(p || 0);
        if (prec !== null && prec < 0) prec = null;
        const v = arg(pos ? Number(pos) : 0);
        const zero = flags.includes('0') && !left;
        if (conv === 's') {
          let t = toStr(v);
          if (prec !== null) t = Array.from(t).slice(0, prec).join('');
          return pad(t, '', '', width, left, zero);
        }
        if (conv === 'c') return pad(String.fromCodePoint(Math.max(0, Math.trunc(toNum(v))) % 0x110000), '', '', width, left, zero);
        const n = toNum(v);
        const plus = flags.includes('+') ? '+' : flags.includes(' ') ? ' ' : '';
        if (!Number.isFinite(n)) {
          const t = Number.isNaN(n) ? 'NaN' : 'Inf';
          return pad(t, n < 0 ? '-' : Number.isNaN(n) ? '' : plus, '', width, left, false);
        }
        if ('diuoxXbB'.includes(conv)) {
          let b = intOf(n);
          let sign = '';
          if (conv === 'd' || conv === 'i') {
            if (b > 9223372036854775807n || b < -9223372036854775808n) b = BigInt.asIntN(64, b > 0n ? (b > 18446744073709551615n ? 18446744073709551615n : b) : -9223372036854775808n);
            if (b < 0n) {
              sign = '-';
              b = -b;
            } else sign = plus;
          } else {
            b = b < 0n ? BigInt.asUintN(64, b) : b > 18446744073709551615n ? 18446744073709551615n : b;
          }
          const radix = { o: 8, x: 16, X: 16, b: 2, B: 2 }[conv] || 10;
          let digits = b.toString(radix);
          if (conv === 'X') digits = digits.toUpperCase();
          if (prec !== null) digits = prec === 0 && b === 0n ? '' : digits.padStart(prec, '0');
          let prefix = '';
          if (flags.includes('#') && b !== 0n) {
            if (conv === 'o') digits = digits[0] === '0' ? digits : '0' + digits;
            else if (radix !== 10) prefix = '0' + conv;
          }
          return pad(digits, sign, prefix, width, left, zero && prec === null);
        }
        const neg = n < 0 || Object.is(n, -0);
        const x = Math.abs(n);
        const pr = prec === null ? 6 : prec;
        let body;
        if (conv === 'f' || conv === 'F') body = fixedOf(x, pr);
        else if (conv === 'e' || conv === 'E') body = expOf(x, pr, conv === 'E');
        else body = genOf(x, pr, flags.includes('#'), conv === 'G');
        if (flags.includes('#') && !body.includes('.') && (conv === 'f' || conv === 'F' || conv === 'e' || conv === 'E')) {
          body = body.replace(/(?=[eE]|$)/, '.');
        }
        return pad(body, neg ? '-' : plus, '', width, left, zero);
      });
    },
    int(v) {
      return Math.trunc(toNum(v));
    },
    abs(v) {
      return Math.abs(toNum(v));
    },
    scalar(v) {
      if (Array.isArray(v)) return v.length;
      if (isHash(v)) return Object.keys(v).length;
      return v;
    },
    // A hash's keys in its order (the server's JSON's, then as added: see ORDER in lyn.js); an array's indexes
    keys(h) {
      if (Array.isArray(h)) return h.map((_, i) => i);
      return isHash(h) ? php.ownKeys(h) : [];
    },
    // A hash's values in the order keys() gives (read through state's proxy, so changes to them re-render)
    values(h) {
      if (Array.isArray(h)) return h.slice();
      return isHash(h) ? php.ownKeys(h).map((k) => h[k]) : [];
    },
    // `delete $h->{k}`: the key out (keeping the others' order), its value returned; `delete $a->[i]` undefs it
    delete(h, k, kind) {
      if (kind === 'hash' && Array.isArray(h)) pl.hv(h);
      if (kind === 'array' && isHash(h)) pl.av(h);
      if (Array.isArray(h)) {
        const i = pl.ix(h, k);
        if (i >= h.length) return null;
        const v = h[i] ?? null;
        if (i === h.length - 1) h.length = i; else h[i] = null;
        return v;
      }
      if (!isHash(h)) return null;
      const key = pl.pk(k);
      if (!Object.prototype.hasOwnProperty.call(h, key)) return null;
      const v = h[key];
      php.delKey(h, key);
      return v;
    },
    // (1 or "", as Perl's tests give, so they read as the server's when shown)
    exists(h, k) {
      return isHash(h) && Object.prototype.hasOwnProperty.call(h, pl.pk(k)) ? 1 : '';
    },
    map(arr, fn) {
      return Array.isArray(arr) ? arr.map((v, i) => fn(v, i)) : [];
    },
    grep(arr, fn) {
      return Array.isArray(arr) ? arr.filter((v, i) => pl.truthy(fn(v, i))) : [];
    },
    reverse(v) {
      if (Array.isArray(v)) return v.slice().reverse();
      return Array.from(toStr(v)).reverse().join('');
    },
    sort(arr, cmp) {
      if (!Array.isArray(arr)) return [];
      const copy = arr.slice();
      return cmp ? copy.sort(cmp) : copy.sort((a, b) => strCmp(toStr(a), toStr(b))); // Perl's sort: by code point
    },
    slice(arr, offset, len) {
      if (!Array.isArray(arr)) return [];
      const n = arr.length;
      let start = Math.trunc(toNum(offset));
      if (start < 0) start = Math.max(0, n + start);
      if (len === undefined || len === null) return arr.slice(start);
      const l = Math.trunc(toNum(len));
      return l < 0 ? arr.slice(start, Math.max(start, n + l)) : arr.slice(start, start + l);
    },
    sort_by(rows, key, dir) {
      if (!Array.isArray(rows)) return [];
      const k = toStr(key);
      const sign = toStr(dir).toLowerCase() === 'desc' ? -1 : 1;
      if (k === '') return rows.slice();
      const cmp = (x, y) => {
        const a = isHash(x) ? x[k] : null;
        const b = isHash(y) ? y[k] : null;
        if (looksNum(a) && looksNum(b)) return toNum(a) - toNum(b);
        const sa = toStr(a).toLowerCase();
        const sb = toStr(b).toLowerCase();
        return sa < sb ? -1 : sa > sb ? 1 : 0;
      };
      return rows.slice().sort((x, y) => sign * cmp(x, y));
    },
    // The smallest / largest item itself, as the server's min() / max() give it ("10" stays a string)
    min(...args) {
      const flat = args.length === 1 && Array.isArray(args[0]) ? args[0] : args;
      let m = flat.length ? flat[0] : null;
      for (const v of flat) if (toNum(v) < toNum(m)) m = v;
      return m;
    },
    max(...args) {
      const flat = args.length === 1 && Array.isArray(args[0]) ? args[0] : args;
      let m = flat.length ? flat[0] : null;
      for (const v of flat) if (toNum(v) > toNum(m)) m = v;
      return m;
    },
    sum(arr, fn) {
      if (!Array.isArray(arr)) return 0;
      let acc = 0;
      for (let i = 0; i < arr.length; i++) acc += toNum(fn ? fn(arr[i], i) : arr[i]);
      return acc;
    },
    // `A .. B`: the integers from A to B; with strings that aren't numbers, Perl's magic string sequence ('a' ..
    // 'e', 'aa' .. 'zz', '01' .. '10'), up to B or to B's length
    range(a, b) {
      const out = [];
      const numeric = typeof a !== 'string' || typeof b !== 'string' || (looksNum(a) && looksNum(b) && !/^0\d/.test(a));
      if (numeric) {
        const lo = Math.trunc(toNum(a));
        const hi = Math.trunc(toNum(b));
        if (hi - lo > 1e7) throw new Error('Range iterator outside integer range');
        for (let i = lo; i <= hi; i++) out.push(i);
        return out;
      }
      if (a === '' || !/^[a-zA-Z]*[0-9]*$/.test(a)) return [a];
      let s = a;
      while (s.length <= b.length && out.length < 1e7) {
        out.push(s);
        if (s === b) break;
        s = strInc(s);
      }
      return out;
    },
    // A list as an array: an array reference's items (`@{$r}`), none for undef
    list(v) {
      if (Array.isArray(v)) return v;
      if (v === null || v === undefined) return [];
      throw new Error('Not an ARRAY reference');
    },
    // `%$h` in a list: its keys and values, in its order
    pairs(h) {
      if (h === null || h === undefined) return [];
      if (!isHash(h)) throw new Error('Not a HASH reference');
      const out = [];
      for (const k of php.ownKeys(h)) out.push(k, h[k]);
      return out;
    },
    // `my %h = LIST` / `{ %$a, k => v }`: a hash from key/value pairs, keys in their order
    hash(items) {
      const a = isHash(items) ? pl.pairs(items) : pl.list(items);
      const out = {};
      for (let i = 0; i < a.length; i += 2) php.setKey(out, pl.pk(a[i]), i + 1 < a.length ? a[i + 1] : null);
      return out;
    },
    // `$s =~ /re/`: 1 or "", and $&, $1, $2... after a match
    match(s, re) {
      re.lastIndex = 0;
      const m = re.exec(toStr(s));
      if (!m) return '';
      lastMatch(Array.from(m, (x) => (x === undefined ? null : x)));
      return 1;
    },
    // `$1` (n 1), `$&` (n 0): from the last successful match, undef without one
    cap(n) {
      const m = lastMatch();
      return m && n < m.length ? m[n] : null;
    },
    // `s/re/repl/`: [the new string, how many were replaced]. repl is called for each match, after $1... are set
    subst(s, re, repl) {
      let count = 0;
      re.lastIndex = 0;
      const out = toStr(s).replace(re, (...m) => {
        const end = typeof m[m.length - 1] === 'object' && m[m.length - 1] !== null ? m.length - 3 : m.length - 2;
        lastMatch(m.slice(0, end).map((x) => (x === undefined ? null : x)));
        count++;
        return toStr(repl());
      });
      return [out, count];
    },
    // Perl's ++: undef is 1, a number or a numeric string plus one, a string like "az" or "a9" the next one ("ba", "b0")
    inc(v) {
      if (typeof v === 'string' && v !== '' && /^[a-zA-Z]*[0-9]*$/.test(v) && !looksNum(v)) return strInc(v);
      return toNum(v) + 1;
    },
    dec(v) {
      return toNum(v) - 1;
    },
    // `map { (A, B) } LIST`: each item gives a list
    mapl(arr, fn) {
      const out = [];
      if (Array.isArray(arr)) arr.forEach((v, i) => out.push(...pl.list(fn(v, i))));
      return out;
    },
    pop(arr) {
      return Array.isArray(arr) && arr.length ? (arr.pop() ?? null) : null;
    },
    shift(arr) {
      return Array.isArray(arr) && arr.length ? (arr.shift() ?? null) : null;
    },
    // `die`: an error whose message is the text given (eval's $@)
    die(...msg) {
      const t = msg.map(toStr).join('');
      throw new Error(t === '' ? 'Died' : t);
    },
    z_index(layer, offset) {
      const base = { base: 0, dropdown: 1000, sticky: 1100, overlay: 1200, modal: 1300, popover: 1400, toast: 1500, tooltip: 1600 };
      return (base[toStr(layer || 'base')] ?? 0) + toNum(offset);
    },
    z_index_next(layer) {
      const store = zStore();
      const key = toStr(layer || 'modal');
      const cur = store[key] !== undefined ? store[key] : pl.z_index(key, 0);
      const next = cur + 1;
      store[key] = next;
      return next;
    },
    z_index_release(layer, val) {
      const store = zStore();
      const key = toStr(layer || 'modal');
      if (store[key] === val) store[key] = Math.max(pl.z_index(key, 0), val - 1);
      return null;
    },
    is_allowed(key) {
      const raw = toStr(key);
      const wanted = raw.split(/[|,]+/).map((s) => s.trim().toLowerCase()).filter(Boolean);
      if (wanted.length === 0) return false;
      let grants = Array.isArray(global.__lyn_permissions) ? global.__lyn_permissions : null;
      if (!grants && typeof document !== 'undefined' && document && document.querySelector) {
        const meta = document.querySelector('meta[name="lyn-permissions"]');
        if (meta) {
          try {
            const parsed = JSON.parse(meta.getAttribute('content') || '[]');
            if (Array.isArray(parsed)) grants = parsed;
          } catch (_) {}
        }
      }
      if (!grants || grants.length === 0) return false;
      for (const needle of wanted) {
        for (const rawGrant of grants) {
          const g = toStr(rawGrant).trim().toLowerCase();
          if (!g) continue;
          if (g === '*' || g === needle) return true;
          if ((g.endsWith('.*') || g.endsWith(':*')) && needle.startsWith(g.slice(0, -1))) return true;
        }
      }
      return false;
    },
    isAllowed(key) {
      return pl.is_allowed(key);
    }
  };

  return pl;
});
