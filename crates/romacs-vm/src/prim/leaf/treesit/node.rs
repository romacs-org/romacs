//! Node validity, navigation, positions and subtree measurements.
use super::{Fault, Kind, Leaf, Out, R, RECURSION_LIMIT, Value, native, ts};
use crate::quit::{NativeStop, Steps, Stopped};

fn node_index_fallback(mut node: native::Node, named: bool, stop: &NativeStop) -> Result<i64, Stopped> {
    let mut count = 0i64;
    let mut steps = Steps::default();
    while let Some(prev) = if named { node.prev_named_sibling() } else { node.prev_sibling() } {
        if steps.tick() && stop.due() { return Err(Stopped); }
        count += 1;
        node = prev;
    }
    Ok(count)
}

/// Index of TARGET among its parent's children (named only when NAMED),
/// stopping with `Stopped` when STOP asks.
fn node_index_in(root: native::Node, target: native::Node, named: bool, stop: &NativeStop) -> Result<i64, Stopped> {
    let found = native::with_scratch_cursor(root, |cursor| {
        if !native::goto_node(cursor, target, target.start(), target.end(), RECURSION_LIMIT) {
            return Ok(None);
        }
        if !cursor.parent() { return Ok(Some(0)); }
        if !named && target.start() < target.end()
            && let Some(index) = cursor.first_child_for_byte(target.start())
        {
            if cursor.node().same(target) {
                return Ok(Some(i64::try_from(index).unwrap_or(i64::MAX)));
            }
            cursor.parent();
        }
        if !cursor.first_child() { return Ok(Some(0)); }
        let mut count = 0i64;
        let mut steps = Steps::default();
        while !cursor.node().same(target) {
            if steps.tick() && stop.due() { return Err(Stopped); }
            if !named || cursor.node().is_named() { count += 1; }
            if !cursor.next_sibling() { break; }
        }
        Ok(Some(count))
    })?;
    match found {
        Some(index) => Ok(index),
        None => node_index_fallback(target, named, stop),
    }
}

impl Leaf<'_> {
    /// The root node of PARSER's current tree; a parser never parsed (its
    /// notifier re-entered it) parses nothing here.
    pub(crate) fn ts_root(&mut self, parser: Value) -> Out {
        let (tree, timestamp, buffer) = {
            let p = self.ts_parser(parser)?;
            (p.core.borrow_mut().tree.as_mut().map(native::Tree::generation), p.timestamp, p.buffer)
        };
        match tree {
            Some(tree) => {
                let node = tree.root();
                Ok(self.ts_allocate(ts::Object::Node(ts::LispNode { parser, node, tree, timestamp })))
            }
            None => Err(self.ts_signal("treesit-parse-error", &[buffer])),
        }
    }

    fn ts_node_uptodate(&self, node: Value) -> bool {
        let n = self.ts_node(node).ok().expect("a node");
        self.ts_parser(n.parser).is_ok_and(|p| p.timestamp == n.timestamp)
    }
    /// Validate NODE in one lookup without cloning its tree `Arc`.
    fn ts_validate_node(&mut self, node: Value) -> R<(native::Node, Value)> {
        let (ts_node, parser, timestamp) = { let n = self.ts_node(node)?; (n.node, n.parser, n.timestamp) };
        let (p_ts, buffer) = { let p = self.ts_parser(parser)?; (p.timestamp, p.buffer) };
        if p_ts != timestamp { return Err(self.ts_signal("treesit-node-outdated", &[node])); }
        if !self.lifecycle_live_p(buffer) { return Err(self.ts_signal("treesit-node-buffer-killed", &[node])); }
        Ok((ts_node, parser))
    }
    /// Validate NODE and also return its parser's buffer and visible beginning.
    fn ts_validate_node_buf(&mut self, node: Value) -> R<(native::Node, Value, i64)> {
        let (ts_node, parser, timestamp) = { let n = self.ts_node(node)?; (n.node, n.parser, n.timestamp) };
        let (p_ts, buffer, visible_beg) = { let p = self.ts_parser(parser)?; (p.timestamp, p.buffer, p.core.borrow().visible.0) };
        if p_ts != timestamp { return Err(self.ts_signal("treesit-node-outdated", &[node])); }
        if !self.lifecycle_live_p(buffer) { return Err(self.ts_signal("treesit-node-buffer-killed", &[node])); }
        Ok((ts_node, buffer, visible_beg))
    }
    /// `treesit_check_node`: an up-to-date node of a live buffer.
    pub(crate) fn ts_check_node(&mut self, node: Value) -> R<ts::LispNode> {
        self.ts_validate_node(node)?;
        Ok(self.ts_node(node)?.clone())
    }
    pub(super) fn ts_parser_buffer(&self, parser: Value) -> (Value, i64) {
        let p = self.ts_parser(parser).ok().expect("a parser");
        (p.buffer, p.core.borrow().visible.0)
    }
    /// A node's tree offset as a buffer position.
    pub(crate) fn ts_offset_pos(&self, n: &ts::LispNode, offset: u32) -> R<i64> {
        let (buffer, beg) = self.ts_parser_buffer(n.parser);
        self.ts_char(buffer, beg + i64::from(offset))
    }
    fn ts_wrap_node(&mut self, origin: Value, found: Option<native::Node>) -> Value {
        let Some(node) = found else { return Value::NIL };
        let (parser, tree, timestamp) = {
            let n = self.ts_node(origin).ok().expect("a node");
            (n.parser, n.tree.clone(), n.timestamp)
        };
        self.ts_allocate(ts::Object::Node(ts::LispNode { parser, node, tree, timestamp }))
    }

    pub(crate) fn ts_node_type(&mut self, node: Value) -> Out {
        if node == Value::NIL { return Ok(Value::NIL); }
        let (ts_node, _) = self.ts_validate_node(node)?;
        Ok(self.ts_text_value(ts_node.kind().unwrap_or(b"")))
    }
    pub(crate) fn ts_node_bound(&mut self, node: Value, end: bool) -> Out {
        if node == Value::NIL { return Ok(Value::NIL); }
        let (ts_node, buffer, beg) = self.ts_validate_node_buf(node)?;
        let offset = if end { ts_node.end() } else { ts_node.start() };
        Ok(Value::expect_fixnum(self.ts_char(buffer, beg + i64::from(offset))?))
    }
    pub(crate) fn ts_node_string(&mut self, node: Value) -> Out {
        if node == Value::NIL { return Ok(Value::NIL); }
        let (ts_node, _) = self.ts_validate_node(node)?;
        Ok(self.ts_text_value(&ts_node.sexp()))
    }
    pub(crate) fn ts_node_parent(&mut self, node: Value) -> Out {
        if node == Value::NIL { return Ok(Value::NIL); }
        let (ts_node, _) = self.ts_validate_node(node)?;
        let root = self.ts_node(node)?.tree.root();
        let parent = native::with_scratch_cursor(root, |cursor| {
            native::goto_node(cursor, ts_node, ts_node.start(), ts_node.end(), RECURSION_LIMIT)
                .then(|| cursor.parent().then(|| cursor.node())).flatten()
        });
        Ok(self.ts_wrap_node(node, parent))
    }
    /// A child index N (negative from the end) of COUNT children, or None.
    fn ts_index(&self, n: Value, count: u32) -> R<Option<u32>> {
        if !matches!(self.kind(n), Kind::Integer | Kind::Bignum) { return Err(Fault::Wrong("integerp", n)); }
        let mut index = n.integer_value().unwrap_or(i64::MAX);
        if index < 0 { index += i64::from(count); }
        if index < 0 { return Ok(None); }
        u32::try_from(index).map(Some).map_err(|_| Fault::Range1(n))
    }
    pub(crate) fn ts_node_child(&mut self, node: Value, n: Value, named: Value) -> Out {
        if node == Value::NIL { return Ok(Value::NIL); }
        let (ts_node, _) = self.ts_validate_node(node)?;
        let named = named != Value::NIL;
        let Some(index) = self.ts_index(n, ts_node.child_count(named))? else { return Ok(Value::NIL) };
        Ok(self.ts_wrap_node(node, ts_node.child(index, named)))
    }
    pub(crate) fn ts_node_check(&mut self, node: Value, property: Value) -> Out {
        if node == Value::NIL { return Ok(Value::NIL); }
        self.ts_node(node)?;
        self.check_symbol(property)?;
        let name = self.symbol_name(property)?;
        if name == "outdated" { return Ok(Value::from_bool(!self.ts_node_uptodate(node))); }
        let (ts_node, parser) = self.ts_validate_node(node)?;
        let result = match name.as_str() {
            "named" => ts_node.is_named(),
            "missing" => ts_node.is_missing(),
            "extra" => ts_node.is_extra(),
            "has-error" => ts_node.has_error(),
            "live" => { let p = self.ts_parser(parser)?; !p.deleted && self.lifecycle_live_p(p.buffer) }
            _ => {
                let message = self.string("Expecting `named', `missing', `extra', `outdated', `has-error', or `live', but got");
                let error = self.intern("error");
                let data = self.list(&[message, property]);
                return Err(Fault::Signal(error, data));
            }
        };
        Ok(Value::from_bool(result))
    }
    pub(crate) fn ts_node_field_name_for_child(&mut self, node: Value, n: Value) -> Out {
        if node == Value::NIL { return Ok(Value::NIL); }
        let (ts_node, _) = self.ts_validate_node(node)?;
        let Some(index) = self.ts_index(n, ts_node.child_count(false))? else { return Ok(Value::NIL) };
        Ok(ts_node.field_name_for_child(index).map_or(Value::NIL, |name| self.ts_text_value(name)))
    }
    pub(crate) fn ts_node_index(&mut self, node: Value, named: Value) -> Out {
        if node == Value::NIL { return Ok(Value::expect_fixnum(0)); }
        let (ts_node, _) = self.ts_validate_node(node)?;
        let root = self.ts_node(node)?.tree.root();
        let named = named != Value::NIL;
        let index = self.quittable(|cx| cx.unless_stopped(|stop| node_index_in(root, ts_node, named, stop).ok()))?;
        Ok(Value::expect_fixnum(index))
    }
    pub(crate) fn ts_node_field_name(&mut self, node: Value) -> Out {
        if node == Value::NIL { return Ok(Value::NIL); }
        let (ts_node, _) = self.ts_validate_node(node)?;
        let root = self.ts_node(node)?.tree.root();
        let field = native::with_scratch_cursor(root, |cursor| {
            native::goto_node(cursor, ts_node, ts_node.start(), ts_node.end(), RECURSION_LIMIT)
                .then(|| cursor.field_name()).flatten()
        });
        Ok(field.map_or(Value::NIL, |name| self.ts_text_value(name)))
    }
    pub(crate) fn ts_node_child_count(&mut self, node: Value, named: Value) -> Out {
        if node == Value::NIL { return Ok(Value::NIL); }
        let (ts_node, _) = self.ts_validate_node(node)?;
        Ok(Value::expect_fixnum(ts_node.child_count(named != Value::NIL)))
    }
    pub(crate) fn ts_node_child_by_field_name(&mut self, node: Value, field: Value) -> Out {
        if node == Value::NIL { return Ok(Value::NIL); }
        let (ts_node, _) = self.ts_validate_node(node)?;
        let field = self.string_bytes(field)?;
        Ok(self.ts_wrap_node(node, ts_node.child_by_field_name(&field)))
    }
    pub(crate) fn ts_node_sibling(&mut self, node: Value, named: Value, next: bool) -> Out {
        if node == Value::NIL { return Ok(Value::NIL); }
        let (ts_node, _) = self.ts_validate_node(node)?;
        let sibling = match (next, named != Value::NIL) {
            (true, false) => ts_node.next_sibling(),
            (true, true) => ts_node.next_named_sibling(),
            (false, false) => ts_node.prev_sibling(),
            (false, true) => ts_node.prev_named_sibling(),
        };
        Ok(self.ts_wrap_node(node, sibling))
    }
    pub(crate) fn ts_node_first_child_for_pos(&mut self, node: Value, pos: Value, named: Value) -> Out {
        if node == Value::NIL { return Ok(Value::NIL); }
        let (ts_node, buffer, beg) = self.ts_validate_node_buf(node)?;
        let delta = self.ts_position_byte(pos, buffer)? - beg;
        // No child can end after its parent. Avoid the fallback scan at EOF.
        if delta >= i64::from(ts_node.end()) { return Ok(Value::NIL); }
        let target = ts::relative(delta);
        let named = named != Value::NIL;
        // treesit_cursor_first_child_for_byte (bug#60127).
        let child = native::with_scratch_cursor(ts_node, |cursor| {
            if cursor.first_child_for_byte(target).is_none() && !cursor.first_child() { return None; }
            while i64::from(cursor.node().end()) <= delta { if !cursor.next_sibling() { return None; } }
            while named && !cursor.node().is_named() { if !cursor.next_sibling() { return None; } }
            Some(cursor.node())
        });
        Ok(self.ts_wrap_node(node, child))
    }
    pub(crate) fn ts_node_descendant_for_range(&mut self, node: Value, beg: Value, end: Value, named: Value) -> Out {
        if node == Value::NIL { return Ok(Value::NIL); }
        let (ts_node, buffer, visible) = self.ts_validate_node_buf(node)?;
        let (beg_byte, end_byte) = self.ts_position_bytes(beg, end, buffer)?;
        let (b, e) = (ts::relative(beg_byte - visible), ts::relative(end_byte - visible));
        let found = ts_node.descendant_for_range(b, e, named != Value::NIL);
        Ok(self.ts_wrap_node(node, found))
    }
    pub(crate) fn ts_node_eq(&mut self, a: Value, b: Value) -> Out {
        if a == Value::NIL || b == Value::NIL { return Ok(Value::NIL); }
        let (a, b) = (self.ts_node(a)?.node, self.ts_node(b)?.node);
        Ok(Value::from_bool(a.same(b)))
    }
    pub(crate) fn ts_node_parser(&mut self, node: Value) -> Out {
        Ok(self.ts_node(node)?.parser)
    }
    fn ts_stat(&mut self, node: native::Node, limit: Option<(i64, i64)>) -> R<native::Stat> {
        self.quittable(|cx| cx.unless_stopped(|stop| native::subtree_stat(node, limit, stop).ok()))
    }
    /// treesit-subtree-stat: (MAX-DEPTH MAX-WIDTH COUNT) of NODE's subtree.
    pub(crate) fn ts_subtree_stat(&mut self, node: Value) -> Out {
        let ts_node = self.ts_node(node)?.node;
        let stat = self.ts_stat(ts_node, None)?;
        Ok(self.list(&[Value::expect_fixnum(stat.depth), Value::expect_fixnum(stat.width), Value::expect_fixnum(stat.count)]))
    }
    /// `romacs--treesit-subtree-exceeds`: whether NODE's subtree is deeper
    /// than DEPTH or has a node with more than WIDTH children, as
    /// `treesit-subtree-stat` would tell, without walking the rest of it
    /// once it is.
    pub(crate) fn ts_subtree_exceeds(&mut self, node: Value, depth: Value, width: Value) -> Out {
        let ts_node = self.ts_node(node)?.node;
        let (depth, width) = (self.ts_depth(depth)?, self.ts_depth(width)?);
        let stat = self.ts_stat(ts_node, Some((depth, width)))?;
        Ok(Value::from_bool(stat.depth > depth || stat.width > width))
    }
}

#[cfg(test)]
mod tests {
    use super::{Fault, Leaf, Value};
    use crate::Vm;

    fn eval_text(vm: &mut Vm, source: &str) -> String {
        vm.eval_source(source).unwrap_or_else(|e| panic!("{source}: {e}")).display().unwrap()
    }

    #[test]
    fn child_indices_count_from_the_end_and_reject_overflow() {
        let mut vm = Vm::new();
        let leaf = Leaf::new(&mut vm);
        let index = |n: i64| leaf.ts_index(Value::expect_fixnum(n), 2);
        assert!(matches!(index(-3), Ok(None)));
        assert!(matches!(index(-2), Ok(Some(0))));
        assert!(matches!(index(-1), Ok(Some(1))));
        assert!(matches!(index(i64::from(u32::MAX)), Ok(Some(u32::MAX))));
        let wide = i64::from(u32::MAX) + 1;
        assert!(matches!(index(wide), Err(Fault::Range1(n)) if n.integer_value() == Some(wide)));
    }

    #[test]
    fn node_index_nil_root_named_anonymous_and_zero_width() {
        let mut vm = Vm::new();
        let got = eval_text(&mut vm, r#"(progn
            (insert "int a[] = {1, 2, 3};")
            (let* ((root (treesit-parser-root-node (treesit-parser-create 'c)))
                   (init (treesit-search-subtree root "initializer_list"))
                   (n (treesit-node-child-count init))
                   (all nil) (named nil) (i 0))
              (while (< i n)
                (let ((c (treesit-node-child init i)))
                  (setq all (cons (treesit-node-index c) all)
                        named (cons (treesit-node-index c t) named)
                        i (1+ i))))
              (list (treesit-node-index nil) (treesit-node-index nil t)
                    (treesit-node-index root) (treesit-node-index root t)
                    (nreverse all) (nreverse named))))"#);
        // Children of `{1, 2, 3}': { 1 , 2 , 3 }
        assert_eq!(got, "(0 0 0 0 (0 1 2 3 4 5 6) (0 0 1 1 2 2 3))");
        // Missing `;' produces a zero-width node (start == end).
        let missing = eval_text(&mut vm, r#"(progn
            (erase-buffer) (insert "int a = 1")
            (let* ((root (treesit-parser-root-node (treesit-parser-create 'c)))
                   (decl (treesit-node-child root 0))
                   (semi (treesit-node-child decl (1- (treesit-node-child-count decl)))))
              (list (treesit-node-check semi 'missing)
                    (= (treesit-node-start semi) (treesit-node-end semi))
                    (treesit-node-index semi)
                    (treesit-node-index semi t))))"#);
        assert_eq!(missing, "(t t 2 2)");
    }

    #[test]
    fn node_index_and_field_name_match_reference_across_ast() {
        let mut vm = Vm::new();
        let source = r#"(progn
            (insert "/* c */ int f(int x, int y) { int z = x + y; return z; }")
            (let* ((root (treesit-parser-root-node (treesit-parser-create 'c)))
                   (stack (list root)) (bad nil))
              (while stack
                (let* ((node (car stack)) (parent (treesit-node-parent node))
                       (cnt-all 0) (cnt-named 0) (cur node) (i 0))
                  (setq stack (cdr stack))
                  (while (setq cur (treesit-node-prev-sibling cur nil)) (setq cnt-all (1+ cnt-all)))
                  (setq cur node)
                  (while (setq cur (treesit-node-prev-sibling cur t)) (setq cnt-named (1+ cnt-named)))
                  (unless (= (treesit-node-index node) cnt-all) (setq bad (cons 'all bad)))
                  (unless (= (treesit-node-index node t) cnt-named) (setq bad (cons 'named bad)))
                  (let ((got (treesit-node-field-name node))
                        (want (and parent (treesit-node-field-name-for-child parent cnt-all))))
                    (unless (and (equal got want) (eq (and got (multibyte-string-p got)) (and want (multibyte-string-p want))))
                      (setq bad (cons (list 'field got want) bad))))
                  (while (< i (treesit-node-child-count node))
                    (setq stack (cons (treesit-node-child node i) stack) i (1+ i)))))
              (let* ((fn (treesit-search-subtree root "function_definition"))
                     (bin (treesit-search-subtree root "binary_expression"))
                     (cmt (treesit-search-subtree root "comment")))
                (list bad (treesit-node-field-name nil) (treesit-node-field-name root)
                      (treesit-node-field-name cmt)
                      (treesit-node-field-name (treesit-node-child-by-field-name fn "body"))
                      (treesit-node-field-name (treesit-node-child bin 1))))))"#;
        assert_eq!(eval_text(&mut vm, source), "(nil nil nil nil \"body\" \"operator\")");
    }

    #[test]
    fn node_index_and_field_name_validate_node_errors() {
        let mut vm = Vm::new();
        let got = eval_text(&mut vm, r#"(let* ((b (get-buffer-create "ts-err"))
                   (p (progn (set-buffer b) (insert "int a;") (treesit-parser-create 'c)))
                   (old (treesit-parser-root-node p))
                   (wrong (list (condition-case e (treesit-node-index 42) (wrong-type-argument (car e)))
                                (condition-case e (treesit-node-field-name "x") (wrong-type-argument (car e))))))
              (insert " int b;")
              (treesit-parser-root-node p)
              (let ((outdated (list (condition-case e (treesit-node-index old) (treesit-node-outdated (car e)))
                                    (condition-case e (treesit-node-field-name old) (treesit-node-outdated (car e)))))
                    (fresh (treesit-parser-root-node p)))
                (kill-buffer b)
                (list wrong outdated
                      (condition-case e (treesit-node-index fresh) (treesit-node-buffer-killed (car e)))
                      (condition-case e (treesit-node-field-name fresh) (treesit-node-buffer-killed (car e))))))"#);
        assert_eq!(got, "((wrong-type-argument wrong-type-argument) (treesit-node-outdated treesit-node-outdated) treesit-node-buffer-killed treesit-node-buffer-killed)");
    }

    #[test]
    fn node_index_polls_quit_on_wide_parent_and_exposes_docstrings() {
        let mut vm = Vm::new();
        let signal = std::sync::Arc::new(crate::QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let last = vm.eval_source_raw(r#"(progn
            (insert "int a[] = {")
            (let ((i 0)) (while (< i 5000) (insert (if (= i 0) "0" ", 1")) (setq i (1+ i))))
            (insert "};")
            (let* ((root (treesit-parser-root-node (treesit-parser-create 'c)))
                   (init (treesit-search-subtree root "initializer_list")))
              (treesit-node-child init (1- (treesit-node-child-count init)))))"#).unwrap();
        assert_eq!(Leaf::new(&mut vm).ts_node_index(last, Value::NIL).ok().and_then(Value::integer_value), Some(10000));
        let (outcome, polls) = crate::quit::query_polls::count_once(2, || {
            Leaf::new(&mut vm).ts_node_index(last, Value::TRUE)
        });
        assert_eq!(outcome.ok().and_then(Value::integer_value), Some(5000));
        assert!(polls > 2, "expected multiple quit polls, got {polls}");
        assert!(signal.interrupt());
        let quit = vm.intern("quit");
        assert!(matches!(Leaf::new(&mut vm).ts_node_index(last, Value::TRUE), Err(Fault::Signal(s, _)) if s == quit));
        let idx_doc = eval_text(&mut vm, "(internal-subr-documentation (symbol-function 'treesit-node-index))");
        let fld_doc = eval_text(&mut vm, "(internal-subr-documentation (symbol-function 'treesit-node-field-name))");
        assert!(idx_doc.contains("Return the index of NODE in its parent.") && idx_doc.contains("(fn NODE &optional NAMED)"));
        assert!(fld_doc.contains("Return the field name of NODE as a child of its parent.") && fld_doc.contains("(fn NODE)"));
    }

    #[test]
    fn node_index_handles_mid_production_missing_and_deep_fallback() {
        let mut vm = Vm::new();
        let mid = eval_text(&mut vm, r#"(progn
            (insert "void f(){for(i=0;i<10 i++){}}")
            (let* ((root (treesit-parser-root-node (treesit-parser-create 'c)))
                   (loop (treesit-search-subtree root "for_statement"))
                   (n (treesit-node-child-count loop)) (saw-missing nil) (bad nil) (i 0))
              (while (< i n)
                (let* ((c (treesit-node-child loop i)) (cur c) (all 0) (named 0))
                  (when (treesit-node-check c 'missing) (setq saw-missing t))
                  (while (setq cur (treesit-node-prev-sibling cur nil)) (setq all (1+ all)))
                  (setq cur c)
                  (while (setq cur (treesit-node-prev-sibling cur t)) (setq named (1+ named)))
                  (unless (and (= (treesit-node-index c) all) (= (treesit-node-index c t) named)
                               (equal (treesit-node-field-name c) (treesit-node-field-name-for-child loop all)))
                    (setq bad (cons i bad))))
                (setq i (1+ i)))
              (list saw-missing bad)))"#);
        assert_eq!(mid, "(t nil)");
        let deep = format!(r#"(progn
            (erase-buffer) (insert "void f(){{{0}int x = 1;{1}}}")
            (let* ((root (treesit-parser-root-node (treesit-parser-create 'c)))
                   (node (treesit-node-child-by-field-name (treesit-node-child root 0) "body")) (d 0))
              (while (< d 1010) (setq node (treesit-node-child node 0 t) d (1+ d)))
              (let ((init (treesit-node-child (treesit-node-child node 0 t) 1))
                    (all nil) (named nil) (parents nil) (fields nil) (i 0))
                (while (< i (treesit-node-child-count init))
                  (let ((c (treesit-node-child init i)))
                    (setq all (cons (treesit-node-index c) all)
                          named (cons (treesit-node-index c t) named)
                          parents (cons (treesit-node-parent c) parents)
                          fields (cons (treesit-node-field-name c) fields)
                          i (1+ i))))
                (list (treesit-node-type init) (nreverse all) (nreverse named) parents fields))))"#,
            "{".repeat(1010), "}".repeat(1010));
        assert_eq!(eval_text(&mut vm, &deep), "(\"init_declarator\" (0 1 2) (0 1 1) (nil nil nil) (nil nil nil))");
    }

    #[test]
    fn query_literal_with_nul_signals_node_type_error() {
        let mut vm = Vm::new();
        let controls = eval_text(&mut vm, r#"(progn
            (insert "if (x) { \"a\\0b\"; }")
            (let* ((root (treesit-parser-root-node (treesit-parser-create 'c)))
                   (ok-if (treesit-query-p (treesit-query-compile 'c "\"if\" @k" t)))
                   (ok-err (treesit-query-p (treesit-query-compile 'c "(ERROR) @e" t)))
                   (ok-miss (treesit-query-p (treesit-query-compile 'c "(MISSING \";\") @m" t)))
                   (prefix (condition-case e (treesit-query-compile 'c "\"i\" @k" t)
                             (treesit-query-error (list (nth 1 e) (nth 2 e)))))
                   (pred-ok (treesit-query-p (treesit-query-compile 'c "((string_literal) @s (#eq? @s \"a\\0b\"))" t)))
                   (bad-str nil) (bad-sexp nil) (bad-miss nil) (k 0))
              (while (<= k 64)
                (let* ((pad (make-string k ?x))
                       (q-str (format "\"if\\0%s\" @k" pad))
                       (q-sexp (list (concat "if" (string 0) pad) '@k))
                       (q-miss (format "(MISSING \"if\\0%s\") @m" pad))
                       (check (lambda (q want)
                                (condition-case e (progn (treesit-query-compile 'c q t) 'compiled)
                                  (treesit-query-error (unless (equal (list (nth 1 e) (nth 2 e)) want) (list (nth 1 e) (nth 2 e)))))))
                       (r-str (funcall check q-str '("Node type error at" 2)))
                       (r-sexp (funcall check q-sexp '("Node type error at" 2)))
                       (r-miss (funcall check q-miss '("Node type error at" 11))))
                  (if r-str (setq bad-str (cons (cons k r-str) bad-str)))
                  (if r-sexp (setq bad-sexp (cons (cons k r-sexp) bad-sexp)))
                  (if r-miss (setq bad-miss (cons (cons k r-miss) bad-miss))))
                (setq k (1+ k)))
              (list (treesit-node-type root) ok-if ok-err ok-miss prefix pred-ok
                    (nreverse bad-str) (nreverse bad-sexp) (nreverse bad-miss))))"#);
        assert_eq!(controls, "(\"translation_unit\" t t t (\"Node type error at\" 2) t nil nil nil)");
    }

    #[test]
    fn child_by_field_name_with_nul_returns_nil() {
        let mut vm = Vm::new();
        let got = eval_text(&mut vm, r#"(progn
            (insert "int f(void) { return 0; }")
            (let* ((root (treesit-parser-root-node (treesit-parser-create 'c)))
                   (fn (treesit-search-subtree root "function_definition"))
                   (valid (treesit-node-type (treesit-node-child-by-field-name fn "body")))
                   (prefix (treesit-node-child-by-field-name fn "bod"))
                   (matched nil) (k 0))
              (while (<= k 64)
                (let ((child (treesit-node-child-by-field-name fn (concat "body" (string 0) (make-string k ?x)))))
                  (if child (setq matched (cons (list k (treesit-node-type child)) matched))))
                (setq k (1+ k)))
              (list valid prefix (nreverse matched))))"#);
        assert_eq!(got, "(\"compound_statement\" nil nil)");
    }
}
