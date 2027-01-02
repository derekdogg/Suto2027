unit ImportNatives;

// ============================================================
// Module import natives
//
//   require(path) -> dict
//     Loads, compiles, executes, and caches the named .lox file (or a
//     registered native module) and returns its exported names as a dict.
//     - Everything defined at a module's top level (var / fun / record)
//       is exported.
//     - Re-requiring the same canonical path returns the same dict object.
//     - Cycles are legal: a re-entrant require of a module that is still
//       loading returns its (partially populated) dict immediately.
//     - Paths resolve relative to the directory of the file whose code calls
//       require (or the host-set script dir / CWD for the top-level script),
//       whenever it is called. A module function given a relative path
//       looks beside the module, not beside its caller: pass a full path,
//       made with scriptDir(), for a file of the caller's. '.lox' is
//       appended only when the request has no extension at all.
//     - A module whose load fails is marked Failed and is re-attempted on
//       the next require (failures don't poison the cache).
//
//   Native modules are registered from Pascal via RegisterNativeLoxModule
//   (two-tier registry: builders here, instances in the module cache).
//   A tiny 'demo' module (version, twice(x)) exercises this path.
//
//   scriptDir() -> string
//     Returns the host-set script base directory (the directory of the
//     .lox file that was loaded as the top-level script), with a trailing
//     path separator. Returns '' if no base dir has been set. Handy for
//     opening data files (readFile, sqlExec DDL, etc.) that ship next to
//     the script, without depending on the current working directory.
// ============================================================

interface

uses
  Suto;

type
  // Populates a freshly created (and already GC-rooted) module dict.
  TNativeModuleBuilder = procedure(dict : pObjDictionary);

procedure RegisterImportNatives;

// Registers a Pascal-implemented module under `name`. The builder runs once,
// on the first require(name); later requires return the cached dict.
procedure RegisterNativeLoxModule(const name : string; builder : TNativeModuleBuilder);

// Base directory used to resolve requires made by the top-level script
// (which reaches the VM as bare source text, without a path). Hosts should
// call this with the script file's directory before running it; when unset,
// resolution falls back to the current working directory.
procedure SetScriptBaseDir(const dir : string);

// A data-file path as a script means it: absolute paths unchanged, relative
// ones against the folder of the file whose code is calling (a module's own
// folder, else the host-set script dir, else the CWD). Used for
// images and other assets so demos find their files wherever they run.
function ResolveScriptRelativePath(const raw : string) : string;

implementation

uses
  System.SysUtils, System.Classes, System.IOUtils, System.Generics.Collections,
  NativeRegistry;

type
  TModuleState = (msLoading, msLoaded, msFailed);

  PModuleEntry = ^TModuleEntry;
  TModuleEntry = record
    // Heap-allocated so the TValue slot has a stable address for
    // RegisterGCRoot — the root keeps the module dict alive from the moment
    // the entry is created (before its body runs) for the VM's lifetime.
    DictValue : TValue;
    State     : TModuleState;
  end;

var
  // Canonical path (lowercased) or native-module name -> cache entry.
  ModuleCache    : TDictionary<string, PModuleEntry>;
  // Native-module name -> builder. Populated at unit init / by hosts;
  // survives across VM restarts (like defineNative registrations).
  NativeBuilders : TDictionary<string, TNativeModuleBuilder>;
  // Folder of every module compiled so far; a function's moduleId is its
  // index here plus 1.
  ModuleDirs     : TList<string>;
  ScriptBaseDir  : string;

procedure SetScriptBaseDir(const dir : string);
begin
  // scriptDir()'s contract (see unit header) is "trailing separator or empty".
  if dir = '' then
    ScriptBaseDir := ''
  else
    ScriptBaseDir := IncludeTrailingPathDelimiter(dir);
end;

procedure RegisterNativeLoxModule(const name : string; builder : TNativeModuleBuilder);
begin
  NativeBuilders.AddOrSetValue(name, builder);
end;

// Entries hold a GC root pointing at their heap-allocated DictValue slot.
// Unregister the root before Dispose so that if a VM is still live when this
// runs, its ExtraRoots list never retains a pointer into freed PModuleEntry
// memory. When VM is nil (host has already called FreeVM before unit
// finalization runs, or we're being called from RegisterImportNatives right
// after a fresh initVM where the root list is empty anyway) there's nothing
// to unregister — skip the call to avoid a nil-pointer AV inside
// UnregisterGCRoot's VM.ExtraRootCount deref.
procedure ClearModuleCache;
var
  entry : PModuleEntry;
begin
  for entry in ModuleCache.Values do
  begin
    if VM <> nil then
      UnregisterGCRoot(entry^.DictValue);
    Dispose(entry);
  end;
  ModuleCache.Clear;
  ModuleDirs.Clear;
end;

// Library folders, searched when a relative require isn't found next to the
// importing file: each folder in the SUTO_LIB environment variable (';'
// separated), then a 'lib' folder beside the exe, one level up, or two
// levels up -- the last covers a build in Win64\Release finding the repo's
// lib\ folder. This is how require("json") finds lib\json.lox from any
// script.
function FindInLibraryDirs(const candidate : string; out fullPath : string) : Boolean;
var
  dirs : TArray<string>;
  dir, exeDir : string;
begin
  Result := False;
  dirs := GetEnvironmentVariable('SUTO_LIB').Split([';'], TStringSplitOptions.ExcludeEmpty);
  exeDir := ExtractFilePath(ParamStr(0));
  dirs := dirs + [TPath.Combine(exeDir, 'lib'),
                  TPath.Combine(exeDir, '..\lib'),
                  TPath.Combine(exeDir, '..\..\lib')];
  for dir in dirs do
  begin
    fullPath := ExpandFileName(TPath.Combine(Trim(dir), candidate));
    if FileExists(fullPath) then
      Exit(True);
  end;
end;

// The folder that relative paths start from: that of the file whose code is
// calling, whenever it was loaded.
function CallerDir : string;
var
  id : Integer;
begin
  id := CallingModuleId;
  if (id > 0) and (id <= ModuleDirs.Count) then
    Result := ModuleDirs[id - 1]
  else if ScriptBaseDir <> '' then
    Result := ScriptBaseDir
  else
    Result := GetCurrentDir;
end;

// Path resolution per proposal §4.1: relative to the importing file (falling
// back to the host-set script dir, then CWD), '.lox' appended only when no
// extension is present, then canonicalised with ExpandFileName.
function ResolveModulePath(const raw : string; out fullPath : string) : Boolean;
var
  candidate : string;
begin
  candidate := StringReplace(raw, '/', '\', [rfReplaceAll]);
  if ExtractFileExt(candidate) = '' then
    candidate := candidate + '.lox';

  if TPath.IsPathRooted(candidate) then
    fullPath := ExpandFileName(candidate)
  else
  begin
    fullPath := ExpandFileName(TPath.Combine(CallerDir, candidate));
  end;
  Result := FileExists(fullPath);
  if not Result and not TPath.IsPathRooted(candidate) then
    Result := FindInLibraryDirs(candidate, fullPath);
end;

function ResolveScriptRelativePath(const raw : string) : string;
var
  candidate : string;
begin
  candidate := StringReplace(raw, '/', '\', [rfReplaceAll]);
  if TPath.IsPathRooted(candidate) then
    Exit(ExpandFileName(candidate));
  Result := ExpandFileName(TPath.Combine(CallerDir, candidate));
end;

function NewCacheEntry(const key : string; dict : pObjDictionary;
  state : TModuleState) : PModuleEntry;
begin
  New(Result);
  Result^.DictValue := CreateObject(pObj(dict));
  Result^.State := state;
  RegisterGCRoot(Result^.DictValue);
  ModuleCache.Add(key, Result);
end;

function RequireNative(argCount : integer; args : pValue) : TValue;
var
  raw, fullPath, key : string;
  content : AnsiString;
  entry : PModuleEntry;
  dict : pObjDictionary;
  builder : TNativeModuleBuilder;
  closure : pObjClosure;
  closureVal, ret : TValue;
  res : TInterpretResult;
begin
  Result := CreateNilValue;
  if not ArgPath(args[0], 'require', raw) then Exit;

  // --- Tier 1: registered native module (bare name, no path separator).
  if (Pos('/', raw) = 0) and (Pos('\', raw) = 0) and
     NativeBuilders.TryGetValue(raw, builder) then
  begin
    if ModuleCache.TryGetValue(raw, entry) then
      Exit(entry^.DictValue);
    dict := newDictionary(VM.MemTracker);
    entry := NewCacheEntry(raw, dict, msLoaded);
    builder(dict);
    Exit(entry^.DictValue);
  end;

  // --- Tier 2: .lox file.
  if not ResolveModulePath(raw, fullPath) then
  begin
    RuntimeError('require: module ''' + raw + ''' not found');
    Exit;
  end;
  // Windows filesystem is case-insensitive; fold the canonical path so
  // require("Lib/X.lox") and require("lib/x.lox") share one cache entry.
  key := AnsiLowerCase(fullPath);

  if ModuleCache.TryGetValue(key, entry) then
  begin
    if entry^.State in [msLoaded, msLoading] then
      // msLoading is the cycle case: hand back the in-flight (partial) dict.
      Exit(entry^.DictValue);
    // msFailed: retire the entry and re-attempt the load from scratch.
    UnregisterGCRoot(entry^.DictValue);
    Dispose(entry);
    ModuleCache.Remove(key);
  end;

  try
    content := ReadScriptFile(fullPath);
  except
    on E: Exception do
    begin
      RuntimeError('require: cannot load ''' + fullPath + ''': ' + E.Message);
      Exit;
    end;
  end;

  dict := newDictionary(VM.MemTracker);
  entry := NewCacheEntry(key, dict, msLoading);

  ModuleDirs.Add(ExtractFilePath(fullPath));
  closure := CompileModuleSource(PAnsiChar(content), dict, ModuleDirs.Count);
  if closure = nil then
  begin
    entry^.State := msFailed;
    RuntimeError('require: compile failed in ''' + fullPath + ''': ' + Parser.ErrorStr);
    Exit;
  end;

  // Root the closure across InvokeCallback's entry (its first pushStack may
  // grow the stack and collect an unrooted closure).
  closureVal := CreateObject(pObj(closure));
  RegisterGCRoot(closureVal);
  try
    res := InvokeCallback(closureVal, [], ret);
  finally
    UnregisterGCRoot(closureVal);
  end;

  if res.code <> INTERPRET_OK then
  begin
    // Runtime error inside the module body: the message is already set and
    // propagates out of require() as a normal runtime error.
    entry^.State := msFailed;
    Exit;
  end;

  entry^.State := msLoaded;
  Result := entry^.DictValue;
end;

// ---- Demo native module: require("demo") -----------------------------------

function DemoTwiceNative(argCount : integer; args : pValue) : TValue;
begin
  if not isNumber(args[0]) then
  begin
    RuntimeError('twice() expects a number.');
    Exit(CreateNilValue);
  end;
  Result := CreateNumber(GetNumber(args[0]) * 2);
end;

procedure PopulateDemoModule(dict : pObjDictionary);
var
  k, v : TValue;
begin
  // The dict itself is rooted by its cache entry; key/value need their own
  // roots across the allocating DictSet calls.
  k := CreateNilValue;
  v := CreateNilValue;
  RegisterGCRoot(k);
  RegisterGCRoot(v);
  try
    k := CreateStringValue('version');
    v := CreateStringValue('1.0');
    DictSet(dict, k, v, VM.MemTracker);

    k := CreateStringValue('twice');
    v := CreateObject(pObj(newNative(DemoTwiceNative, 1, 'twice', VM.MemTracker)));
    DictSet(dict, k, v, VM.MemTracker);
  finally
    UnregisterGCRoot(v);
    UnregisterGCRoot(k);
  end;
end;

// ---- scriptDir() -----------------------------------------------------------
// Exposes the host-set base directory (the folder holding the top-level .lox
// script) to Lox. Scripts pair readFile()/writeFile()/sqlExec() with
// scriptDir() to open sibling data files without depending on CWD.
function ScriptDirNative(argCount : integer; args : pValue) : TValue;
begin
  Result := CreateStringValueW(ScriptBaseDir);
end;

// -----------------------------------------------------------------------------

procedure RegisterImportNatives;
begin
  // Runs from RegisterAllNatives inside every InitVM: the previous VM (and
  // with it every registered root) is gone, so retire stale cache entries.
  ClearModuleCache;
  defineNative('require', RequireNative, 1);
  defineNative('scriptDir', ScriptDirNative, 0);
  RegisterNativeLoxModule('demo', PopulateDemoModule);
end;

initialization
  ModuleCache := TDictionary<string, PModuleEntry>.Create;
  NativeBuilders := TDictionary<string, TNativeModuleBuilder>.Create;
  ModuleDirs := TList<string>.Create;
  RegisterNativeModule(RegisterImportNatives);

finalization
  ClearModuleCache;
  ModuleCache.Free;
  NativeBuilders.Free;
  ModuleDirs.Free;

end.
