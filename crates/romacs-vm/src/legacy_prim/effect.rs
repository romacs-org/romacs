//! What calling each legacy primitive does. `defsubr!` rows state theirs.
use crate::{Primitive, prim::Effect};

impl Primitive {
    // SMELL(long-function): a table, with one arm for each class.
    pub(crate) const fn effect(self) -> Effect {
        use Primitive as Op;
        match self {
            Op::Abs | Op::Integerp | Op::Fixnump
            | Op::Cons | Op::Car | Op::Cdr | Op::CarSafe | Op::Length | Op::List | Op::Vector | Op::Aref
            | Op::CopySequence | Op::Append | Op::Assq | Op::Memq | Op::Nth
            | Op::Null | Op::Consp | Op::Symbolp | Op::Stringp | Op::Eq | Op::Windowp
            | Op::ByteString | Op::EncodeUtf8 | Op::DecodeUtf8 | Op::StringToBytes | Op::IsMultibyte
            | Op::CopyHashTable | Op::HashTableCount | Op::HashTableP
            | Op::HashTableTest | Op::HashTableSize | Op::HashTableWeakness | Op::HashTableRehashSize
            | Op::HashTableRehashThreshold
            | Op::MakeMarker | Op::MakeSparseKeymap | Op::MakeInterpretedClosure
            // An exit is part of the answer.
            | Op::Throw | Op::Signal => Effect::Pure,
            Op::Format | Op::DisplayError => Effect::Settings,
            // A hash table's test may be a Lisp function (hash/user.rs).
            Op::Apply | Op::Gethash => Effect::Calls,
            Op::Puthash | Op::Remhash => Effect::MutatesCalls,
            Op::Nreverse | Op::Aset | Op::Setcar | Op::Setcdr | Op::Clrhash => Effect::MutatesArgs,
            // A marker counts as a number and is `equal' by its position. The name of a hash table's test is a
            // property of a symbol.
            Op::Add | Op::Div | Op::Sub | Op::Mul | Op::Less | Op::Equal | Op::Inc | Op::Dec | Op::Max | Op::Min
            | Op::DeepEqual | Op::Member | Op::MakeHashTable
            | Op::Substring | Op::BufferSubstring | Op::BufferString | Op::CharToByte | Op::ByteToChar
            | Op::GetProperty | Op::RawPropertiesAt | Op::GetCharProperty | Op::GetBuffer
            | Op::MarkerPosition | Op::MarkerBuffer | Op::MarkerInsertionType | Op::OverlayStart | Op::OverlayEnd
            | Op::OverlayGet | Op::OverlaysAt | Op::OverlaysIn | Op::NextOverlayChange
            | Op::MatchString | Op::MatchBeginning | Op::MatchEnd | Op::SyntaxTable
            | Op::StandardSyntaxTable | Op::CopySyntaxTable | Op::Keymapp | Op::CurrentGlobalMap
            | Op::Featurep | Op::Boundp | Op::Fboundp | Op::Get | Op::SymbolValue | Op::SpecialVariableP
            | Op::ErrorMessage | Op::LocateLibrary | Op::Daemonp | Op::CacheStats | Op::CacheEntries
            | Op::SelectedWindow | Op::SelectedFrame | Op::FrameSelectedWindow | Op::FrameRootWindow
            | Op::MinibufferWindow | Op::WindowBuffer | Op::WindowStart | Op::WindowPoint | Op::WindowVscroll
            | Op::WindowParent | Op::WindowNextSibling | Op::WindowPrevSibling | Op::WindowLiveP
            | Op::WindowParameter | Op::WindowParameters | Op::WindowMargins | Op::WindowPixelWidth
            | Op::WindowPixelHeight | Op::WindowTotalWidth | Op::WindowTotalHeight | Op::WindowNewPixel => Effect::Reads,
            // `match-data' fills the list it is given to reuse, and moves markers.
            Op::MatchData | Op::SearchForward | Op::SearchBackward | Op::LookingAt | Op::StringMatch | Op::ReSearchForward
            | Op::ReSearchBackward
            | Op::EncodeBufferUtf8 | Op::DecodeBufferUtf8 | Op::InsertFileBytes | Op::ProcessLines
            | Op::SwitchToBuffer | Op::YankFontLockFace | Op::YankCategory
            | Op::SetMarker | Op::CopyMarker | Op::SetMarkerInsertionType | Op::MakeOverlay | Op::MoveOverlay
            | Op::DeleteOverlay | Op::OverlayPut | Op::SetSyntaxTable | Op::ModifySyntaxEntry
            // `kbd' interns the names of the keys it reads.
            | Op::Kbd | Op::Load | Op::Require | Op::Defalias | Op::Put | Op::Fset | Op::Set | Op::Makunbound
            | Op::MakeLocalVariable | Op::MakeVariableBufferLocal | Op::DefineError | Op::DefineHashTableTest
            | Op::AutoloadDoLoad | Op::Macroexpand | Op::EvalToplevel | Op::CacheClear
            | Op::SetWindowVscroll | Op::DeleteWindowInternal | Op::SetWindowMargins | Op::SetWindowParameter
            | Op::SetWindowStart | Op::SplitWindowInternal | Op::WindowResizeApply | Op::SetWindowNewPixel
            | Op::DefineKey | Op::GlobalSetKey | Op::UseLocalMap
            | Op::EmacsLispMode | Op::MenuBarMode | Op::ForceModeLineUpdate | Op::FormatModeLine
            | Op::DaemonInitialized | Op::ReadHostEvent
            // Retired names, and storage kernels no Lisp calls by name.
            | Op::Insert | Op::DeleteRegion | Op::Narrow | Op::Widen | Op::SetMultibyte | Op::Eval | Op::Provide
            | Op::Message | Op::Nconc | Op::ExpandFileName | Op::FileDirectoryP | Op::BareSymbol | Op::InsertInherit
            | Op::KillNew | Op::CurrentKill | Op::YankPart | Op::YankFinalize | Op::YankPropertyRun
            | Op::InsertBeforeMarkers | Op::RemoveOverlays | Op::HashTableKeys | Op::HashTableValues
            | Op::HashTableContainsP | Op::HashNext | Op::HashKeyAt | Op::HashValueAt | Op::Bignump
            | Op::DisplayDefineFace | Op::FramePixelWidth | Op::FramePixelHeight | Op::SetWindowPoint
            | Op::WindowChild | Op::LookupKey | Op::MakeObsolete | Op::MakeObsoleteVariable
            | Op::SetAdvertisedCallingConvention | Op::CustomVariableP | Op::DefvarBoundp | Op::DefvarSetDefault
            | Op::DefvarFileLocal | Op::TempBuffer | Op::ClosureMetadata | Op::ClosureDocument => Effect::Global,
        }
    }
}
