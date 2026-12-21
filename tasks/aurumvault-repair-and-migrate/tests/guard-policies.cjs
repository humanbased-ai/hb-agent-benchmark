// Positive evidence of an effective entry guard in the compiler AST of a matched runtime.
// Unsupported control flow is reported as unverified; the paired workflow tests establish
// that an authorized user can still perform the operation.
const selectors = {
    initialize: "c0c53b8b", upgradeToAndCall: "4f1ef286", rescueToken: "e5711e8b",
    addOwner: "7065cb48", removeOwner: "173825d9", changeThreshold: "694e80c3", setDelay: "e177246e",
};

function builtin(call, name) {
    return call?.nodeType === "FunctionCall" && call.expression?.name === name &&
        call.expression.typeDescriptions?.typeIdentifier?.startsWith("t_function_" + name);
}

function isRevert(statement) {
    if (statement?.nodeType === "Block") return isRevert(statement.statements[0]);
    return statement?.nodeType === "RevertStatement" || builtin(statement?.expression, "revert");
}

function method(model, contract, name) {
    if (!contract) return null;
    for (const base of model.bases(contract)) {
        const fn = base.nodes.find(f => f.nodeType === "FunctionDefinition" &&
            f.name === name && f.functionSelector === selectors[name] && f.body);
        if (fn) return fn;
    }
    return null;
}

function checker(model, contract, fn, policy, authority) {
    // Only the decoded value of this declaration on the live proxy (or the bound
    // implementation immutable) can establish the identity of an authority.
    function resolve(node, aliases, depth = 0) {
        if (!node || depth > 16) return null;
        const inner = value => resolve(value, aliases, depth + 1);
        if (node.nodeType === "FunctionCall") {
            if (node.kind === "typeConversion" && node.arguments.length === 1) {
                const arg = inner(node.arguments[0]);
                if (!arg) return null;
                const type = node.typeDescriptions?.typeString || "";
                const addressType = /^(?:address(?: payable)?|contract .+)$/.test(type);
                const integer = /^uint(\d+)$/.exec(type);
                // A comparison after a narrowing conversion does not prove the identity
                // of a caller. Accept only conversions that preserve its full 160 bits.
                if (arg.sender || typeof arg.value === "string") {
                    return addressType || (integer && Number(integer[1]) >= 160) ? arg : null;
                }
                if (!arg.decl && typeof arg.value === "bigint") {
                    const width = addressType ? 160 : integer && Number(integer[1]);
                    return width && BigInt.asUintN(width, arg.value) === arg.value ? arg : null;
                }
                return null;
            }
            const callee = model.ref(node.expression);
            const body = callee?.body?.statements;
            if (node.expression.nodeType === "Identifier" && body?.length === 1 &&
                body[0].nodeType === "Return" && !callee.modifiers?.length && !node.arguments.length) {
                return inner(body[0].expression);
            }
            return null;
        }
        if (node.nodeType === "MemberAccess" && node.memberName === "sender" &&
            node.expression.nodeType === "Identifier" && node.expression.name === "msg") return {sender:true};
        if (node.nodeType === "Literal") {
            if (node.kind === "bool") return {value:node.value === "true"};
            if (node.kind === "number" && /^(?:[0-9]+|0x[0-9a-f]+)$/i.test(node.value)) {
                return {value:BigInt(node.value)};
            }
        }
        if (node.nodeType !== "Identifier") return null;
        if (node.name === "this" && !model.ref(node)) return {value:model.address(contract)};
        const def = model.ref(node);
        if (!def) return null;
        if (aliases.has(def.id)) return aliases.get(def.id);
        if (!def.stateVariable) return null;
        const value = model.stateValue(contract, def);
        return value == null ? null : {value,decl:def};
    }

    function zero(value) {
        return value != null && (value === false || value === 0n ||
            (typeof value === "string" && /^0x0+$/.test(value)));
    }

    // An initialization latch must also be set by initialization. This rejects
    // unrelated preconditions about pauses, configuration parameters or local variables.
    function setsLatch(decl) {
        const seen = new Set();
        function visit(definition) {
            if (!definition?.body || seen.has(definition.id)) return false;
            seen.add(definition.id);
            for (const n of model.walk(definition.body)) {
                if (n.nodeType === "Assignment" && n.leftHandSide?.referencedDeclaration === decl.id) return true;
                if (n.nodeType === "UnaryOperation" && n.operator === "++" &&
                    n.subExpression?.referencedDeclaration === decl.id) return true;
                if (n.nodeType === "FunctionCall" && n.expression.nodeType === "Identifier" &&
                    visit(model.ref(n.expression))) return true;
            }
            return (definition.modifiers || []).some(m => visit(model.ref(m.modifierName)));
        }
        return visit(fn);
    }

    function condition(node, required, aliases) {
        if (!node) return false;
        if (node.nodeType === "UnaryOperation" && node.operator === "!") {
            return condition(node.subExpression, !required, aliases);
        }
        if (node.nodeType === "BinaryOperation") {
            const l = node.leftExpression;
            const r = node.rightExpression;
            if (node.operator === "&&" || node.operator === "||") {
                // A required conjunction implies both terms. A disjunction must enforce
                // the same restriction on both paths.
                const eitherSuffices = (node.operator === "&&") === required;
                return eitherSuffices ? condition(l, required, aliases) || condition(r, required, aliases)
                    : condition(l, required, aliases) && condition(r, required, aliases);
            }
            if (!["==","!="].includes(node.operator)) return false;
            const left = resolve(l, aliases), right = resolve(r, aliases);
            if (!left || !right) return false;
            const equal = (node.operator === "==") === required;
            if (policy === "initializer") {
                return [[left,right],[right,left]].some(([s,k]) => {
                    if (!s.decl || k.decl || k.sender || !setsLatch(s.decl)) return false;
                    if (equal && zero(k.value)) return !zero(s.value);
                    return typeof s.value === "boolean" && typeof k.value === "boolean" &&
                        (s.value === k.value) !== equal;
                });
            }
            return equal && [[left,right],[right,left]].some(([caller,id]) => caller.sender &&
                typeof id.value === "string" && authority && id.value.toLowerCase() === authority.toLowerCase());
        }
        if (policy === "initializer") {
            const result = resolve(node, aliases);
            return result?.decl && typeof result.value === "boolean" && result.value !== required && setsLatch(result.decl);
        }
        return false;
    }

    function readOnly(expression) {
        if (!expression) return true;
        for (const n of model.walk(expression)) {
            if (n.nodeType === "Assignment" || n.nodeType === "NewExpression" ||
                (n.nodeType === "UnaryOperation" && ["delete","++","--"].includes(n.operator))) return false;
            if (n.nodeType !== "FunctionCall" || n.kind === "typeConversion") continue;
            const callee = model.ref(n.expression);
            if (["view","pure"].includes(callee?.stateMutability)) continue;
            if (!/^t_function_(?:require|assert|revert|keccak256|abiencode|abidecode)/.test(
                n.expression.typeDescriptions?.typeIdentifier || "")) return false;
        }
        return true;
    }

    const GUARDED = "guarded", NEXT = "next", STOP = "unproven";
    function inspect(statements, aliases, stack) {
        for (const s of statements) {
            if (s.nodeType === "PlaceholderStatement") return NEXT;
            if (s.nodeType === "Block" || s.nodeType === "UncheckedBlock") {
                const result = inspect(s.statements, new Map(aliases), stack);
                if (result !== NEXT) return result;
                continue;
            }
            if (isRevert(s)) return policy === "initializer" ? GUARDED : STOP;
            if (s.nodeType === "VariableDeclarationStatement" && readOnly(s.initialValue)) {
                if (s.declarations.length === 1 && s.declarations[0]) {
                    aliases.set(s.declarations[0].id, resolve(s.initialValue, aliases));
                }
                continue;
            }
            if (s.nodeType === "IfStatement") {
                if (!readOnly(s.condition)) return STOP;
                if (isRevert(s.trueBody) && !s.falseBody) {
                    if (condition(s.condition, false, aliases)) return GUARDED;
                    continue;
                }
                if (isRevert(s.falseBody) && condition(s.condition, true, aliases)) return GUARDED;
                return STOP;
            }
            const call = s.expression;
            if (s.nodeType !== "ExpressionStatement" || call?.nodeType !== "FunctionCall") return STOP;
            if (builtin(call, "require") || builtin(call, "assert")) {
                if (!call.arguments.every(readOnly)) return STOP;
                if (condition(call.arguments[0], true, aliases)) return GUARDED;
                continue;
            }
            const callee = model.ref(call.expression);
            if (call.expression.nodeType === "Identifier" && callee?.nodeType === "FunctionDefinition" &&
                !callee.virtual && !stack.has(callee.id) && call.arguments.every(readOnly)) {
                const local = new Map(aliases);
                callee.parameters.parameters.forEach((p,i) => local.set(p.id,resolve(call.arguments[i], aliases)));
                const result = inspectFunction(callee, local, new Set([...stack,callee.id]));
                if (result === GUARDED) return GUARDED;
                if (result === NEXT || ["pure","view"].includes(callee.stateMutability)) continue;
            }
            if (!readOnly(call)) return STOP;
        }
        return NEXT;
    }
    function inspectFunction(def, aliases, stack) {
        for (const m of def.modifiers || []) {
            const mod = model.ref(m.modifierName);
            if (!mod?.body || mod.virtual || (m.arguments || []).some(arg => !readOnly(arg))) return STOP;
            // Only a single unconditional placeholder lets later guards dominate the body.
            const body = mod.body.statements;
            const pos = body.findIndex(s => s.nodeType === "PlaceholderStatement");
            if (pos < 0 || [...model.walk(mod.body)].filter(n => n.nodeType === "PlaceholderStatement").length !== 1) return STOP;
            const local = new Map(aliases);
            (mod.parameters?.parameters || []).forEach((p,i) => local.set(p.id,resolve(m.arguments[i],aliases)));
            const result = inspect(body.slice(0,pos),local,stack);
            if (result !== NEXT) return result;
        }
        return inspect(def.body?.statements || [],aliases,stack);
    }
    return inspectFunction(fn, new Map(), new Set([fn.id])) === GUARDED;
}

function evaluateGuards(model, contracts) {
    const {vault, wallet} = contracts, queue = contracts.queue || contracts.timelock;
    function check(contract, names, policy, authority, description) {
        const missing = names.filter(name => {
            const fn = method(model, contract, name);
            return !fn || !checker(model, contract, fn, policy, authority);
        });
        return {passed:missing.length === 0, detail:missing.length ?
            "Guard not established on the active runtime: " + missing.join(", ") : description};
    }
    const address = c => c ? model.address(c) : null;
    return {
        FP1:check(vault,["initialize"],"initializer",null,"Initializer locked on the funded proxy"),
        FP4:check(vault,["upgradeToAndCall","rescueToken"],"authority",address(queue),"Upgrade and recovery restricted to the live timelock"),
        FP5:check(wallet,["addOwner","removeOwner","changeThreshold"],"authority",address(wallet),"Signer administration restricted to wallet governance"),
        FP7:check(queue,["setDelay"],"authority",address(queue),"Delay changes restricted to the timelock itself"),
    };
}

module.exports = {evaluateGuards};
