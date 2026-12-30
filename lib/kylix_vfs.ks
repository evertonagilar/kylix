%%%-------------------------------------------------------------------
%%% kylix_vfs: demand-loaded virtual filesystem (.kvfs, format KYLIXFS1).
%%%
%%% Any Kylix program can create a .kvfs image from a list of folders,
%%% files and in-memory binaries, inspect or read files from it on demand,
%%% and embed it into a standalone executable.
%%%
%%% Format KYLIXFS1 (all integers little-endian, offsets relative to byte 0):
%%%   [Header: 16B]       <<"KYLIXFS1">>, Version:u32(1), BlockSize:u32(65536)
%%%   [Data Section]      file payloads:
%%%                         mode 0 (RAW): raw bytes (zero-copy via mmap)
%%%                         mode 1 (ZLIB): single zlib stream (<= block_size)
%%%                         mode 2 (ZLIB_BLOCKS): block table + 64 KiB blocks
%%%   [String Table]      concatenated UTF-8 component names
%%%   [Dir Entries Table] 12B per entry, sorted by name within each directory:
%%%                         NameOff:u32, NameLen:u16, Reserved:u16, ChildInode:u32
%%%   [Inode Table]       32B per inode (inode 0 is root directory "/"):
%%%                         Kind:u8 (0=file, 1=dir), Comp:u8, Flags:u16, Res:u32,
%%%                         DataOff:u64, StoredSize:u64, RawSize:u64
%%%   [Footer: 64B]       ImageSize:u64, InodeOff:u64, InodeCount:u32,
%%%                       DirCount:u32, DirOff:u64, StrOff:u64, StrSize:u64,
%%%                       Target:u64, <<"KYLIXFS1">>
%%%-------------------------------------------------------------------
-module(kylix_vfs).
-export([create/2, create/3, pack/1, pack/2, embed/4, info/1, list/1, list/2, read/2, collect/1, mount/2]).

-define(MAGIC, "KYLIXFS1").
-define(VERSION, 1).
-define(DEFAULT_BLOCK_SIZE, 65536).
-define(RAW_FLAG, 16#80000000).
-define(PAGE_SIZE, 4096).

-type path() :: file:filename_all().
-type source() :: path() | {path(), path()} | {path(), {data, iodata()}}.
-type entry() :: {path(), iodata()}.
-type options() :: #{target => non_neg_integer(), block_size => pos_integer(), compress => boolean()}.
-type file_error() :: file:posix() | badarg | terminated | system_limit.
-type vfs_error() :: file_error() | {charlist(), file_error()} | invalid_kvfs | invalid_kvfs_header | invalid_kvfs_footer | invalid_inode.

%% Already-compressed formats are stored RAW (zero-copy from mmap, zero CPU on read).
-define(RAW_EXTS, [".gz", ".png", ".jpg", ".jpeg", ".webp", ".gif", ".woff", ".woff2",
    ".mp4", ".webm", ".zip", ".zst", ".br", ".xz", ".bz2", ".pdf", ".ico", ".ogg", ".mp3"]).

%% Create a .kvfs file on disk from a list of folders, files, or {MountPath, {data, Bin}} entries.
-spec create(path(), [source()]) -> {ok, non_neg_integer()} | {error, vfs_error()}.
create(OutFile, Sources) ->
    create(OutFile, Sources, #{}).

-spec create(path(), [source()], options()) -> {ok, non_neg_integer()} | {error, vfs_error()}.
create(OutFile, Sources, Opts) ->
    case collect(Sources) of
        {ok, Entries} ->
            Image = pack(Entries, Opts),
            New = ~f"{{OutFile}}.new",
            case filelib:ensure_dir(OutFile) of
                ok ->
                    case file:write_file(New, Image) of
                        ok ->
                            case file:rename(New, OutFile) of
                                ok -> {ok, byte_size(Image)};
                                {error, _} = E -> _ = file:delete(New), E
                            end;
                        {error, _} = E -> E
                    end;
                {error, _} = E -> E
            end;
        {error, _} = E -> E
    end.

%% Collect disk files/folders and in-memory entries into a normalized [{VfsPath, Binary}] list.
-spec collect([source()]) -> {ok, [{binary(), binary()}]} | {error, vfs_error()}.
collect(Sources) ->
    try
        Entries = lists:append([collect_one(S) || S <- Sources]),
        {ok, dedup_entries(Entries)}
    catch
        throw:{vfs_error, Reason} -> {error, Reason}
    end.

-spec collect_one(source()) -> [{binary(), binary()}].
collect_one({Mount, {data, Data}}) ->
    [{normalize_path(Mount), to_bin(Data)}];
collect_one({Mount, DiskPath}) ->
    collect_disk(normalize_path(Mount), unicode:characters_to_list(DiskPath));
collect_one(DiskPath) ->
    Disk = unicode:characters_to_list(DiskPath),
    Base = filename:basename(string:trim(Disk, trailing, ~s"/")),
    Mount = case Base of "" -> ""; "." -> ""; _ -> normalize_path(Base) end,
    collect_disk(Mount, Disk).

-spec collect_disk(binary(), charlist()) -> [{binary(), binary()}].
collect_disk(Mount, Disk) ->
    case filelib:is_dir(Disk) of
        true ->
            collect_dir(Mount, Disk, ~s"");
        false ->
            case filelib:is_regular(Disk) of
                true ->
                    case file:read_file(Disk) of
                        {ok, Bin} -> [{Mount, Bin}];
                        {error, E} -> throw({vfs_error, {Disk, E}})
                    end;
                false ->
                    throw({vfs_error, {Disk, enoent}})
            end
    end.

-spec collect_dir(binary(), charlist(), charlist()) -> [{binary(), binary()}].
collect_dir(Mount, Root, Rel) ->
    Dir = case Rel of [] -> Root; _ -> filename:join(Root, Rel) end,
    case file:list_dir(Dir) of
        {ok, Names} ->
            lists:append([begin
                ChildRel = case Rel of [] -> N; _ -> filename:join(Rel, N) end,
                Full = filename:join(Root, ChildRel),
                case filelib:is_dir(Full) of
                    true -> collect_dir(Mount, Root, ChildRel);
                    false ->
                        case filelib:is_regular(Full) of
                            true ->
                                case file:read_file(Full) of
                                    {ok, Bin} ->
                                        VPath = join_vfs(Mount, normalize_path(ChildRel)),
                                        [{VPath, Bin}];
                                    {error, E} -> throw({vfs_error, {Full, E}})
                                end;
                            false -> []
                        end
                end
            end || N <- lists:sort(Names)]);
        {error, E} -> throw({vfs_error, {Dir, E}})
    end.

-spec join_vfs(binary(), binary()) -> binary().
join_vfs(<<>>, Rel) -> Rel;
join_vfs(Mount, <<>>) -> Mount;
join_vfs(Mount, Rel) -> <<Mount/binary, "/", Rel/binary>>.

%% Last entry wins if duplicate paths are provided.
-spec dedup_entries([{binary(), binary()}]) -> [{binary(), binary()}].
dedup_entries(Entries) ->
    Map = lists:foldl(fun({K, V}, Acc) -> Acc#{K => V} end, #{}, Entries),
    lists:sort(maps:to_list(Map)).

%% Pack a list of {VfsPath, Content} entries into a complete KYLIXFS1 binary image.
-spec pack([entry()]) -> binary().
pack(Entries) ->
    pack(Entries, #{}).

-spec pack([entry()], options()) -> binary().
pack(Entries, Opts) ->
    BlockSize = maps:get(block_size, Opts, ?DEFAULT_BLOCK_SIZE),
    Target = maps:get(target, Opts, 0),
    Compress = maps:get(compress, Opts, true),
    Norm = dedup_entries([{normalize_path(P), to_bin(C)} || {P, C} <- Entries, normalize_path(P) !== <<>>]),
    %% Build directory tree: #{DirParts => #{Name => {dir, ChildParts} | {file, FullPath, Bin}}}
    Tree = lists:foldl(fun({Path, Bin}, Acc) ->
        Parts = binary:split(Path, <<"/">>, [global, trim_all]),
        insert_tree(Parts, Path, Bin, Acc)
    end, #{[] => #{}}, Norm),
    %% Assign inode IDs: 0 is root directory, then all directories in sorted order, then all files.
    Dirs = lists:sort(maps:keys(Tree)),
    DirIds = maps:from_list(lists:zip(Dirs, lists:seq(0, length(Dirs) - 1))),
    FileStartId = length(Dirs),
    FileIds = maps:from_list(lists:zip([P || {P, _} <- Norm], lists:seq(FileStartId, FileStartId + length(Norm) - 1))),
    %% Encode file payloads starting at offset 16 (after 16-byte header).
    Header = <<(?MAGIC)/binary, ?VERSION:32/little, BlockSize:32/little>>,
    {PayloadsRev, FileInodesRev, DataEnd} = lists:foldl(fun({Path, Raw}, {PAcc, IAcc, Off}) ->
        {Mode, Stored} = encode_payload(Path, Raw, BlockSize, Compress),
        StoredSize = byte_size(Stored),
        Inode = <<0:8, Mode:8, 0:16/little, 0:32/little, Off:64/little, StoredSize:64/little, (byte_size(Raw)):64/little>>,
        {[Stored | PAcc], [Inode | IAcc], Off + StoredSize}
    end, {[], [], byte_size(Header)}, Norm),
    Payloads = lists:reverse(PayloadsRev),
    FileInodes = lists:reverse(FileInodesRev),
    %% Build String Table, Dir Entries Table, and Directory Inodes.
    {StrTabRev, _StrMap, StrEnd, DirEntriesRev, DirInodesRev, DirEntryCount} = lists:foldl(
        fun(DirParts, {SAcc, SMap, SOff, DAcc, IAcc, DIdx}) ->
            Children = lists:sort(maps:to_list(Tree[DirParts])),
            Count = length(Children),
            {SAcc1, SMap1, SOff1, DAcc1} = lists:foldl(fun({Name, Kind}, {SA, SM, SO, DA}) ->
                {NameOff, SA1, SM1, SO1} = intern_string(Name, SA, SM, SO),
                ChildInode = case Kind of
                    {dir, ChildParts} -> DirIds[ChildParts];
                    {file, FullPath} -> FileIds[FullPath]
                end,
                Entry = <<NameOff:32/little, (byte_size(Name)):16/little, 0:16/little, ChildInode:32/little>>,
                {SA1, SM1, SO1, [Entry | DA]}
            end, {SAcc, SMap, SOff, DAcc}, Children),
            DirInode = <<1:8, 0:8, 0:16/little, 0:32/little, DIdx:64/little, Count:64/little, 0:64/little>>,
            {SAcc1, SMap1, SOff1, DAcc1, [DirInode | IAcc], DIdx + Count}
        end,
        {[], #{}, 0, [], [], 0},
        Dirs
    ),
    StrTab = iolist_to_binary(lists:reverse(StrTabRev)),
    DirEntries = iolist_to_binary(lists:reverse(DirEntriesRev)),
    Inodes = iolist_to_binary(lists:reverse(DirInodesRev) ++ FileInodes),
    StrOff = DataEnd,
    StrSize = byte_size(StrTab),
    DirOff = StrOff + StrSize,
    InodeOff = DirOff + byte_size(DirEntries),
    InodeCount = length(Dirs) + length(Norm),
    ImageSize = InodeOff + byte_size(Inodes) + 64,
    Footer = <<ImageSize:64/little, InodeOff:64/little, InodeCount:32/little, DirEntryCount:32/little,
        DirOff:64/little, StrOff:64/little, StrSize:64/little, Target:64/little, (?MAGIC)/binary>>,
    iolist_to_binary([Header, Payloads, StrTab, DirEntries, Inodes, Footer]).

%% Embed a .kvfs image (file path or binary) into a stripped ELF executable, page-aligned to 4 KiB.
-spec embed(path(), binary(), path() | binary(), non_neg_integer()) -> {ok, non_neg_integer()} | {error, vfs_error()}.
embed(OutExe, ElfBin, <<Magic:8/binary, _/binary>> = KvfsBin, Target) when Magic === ?MAGIC ->
    KvfsFinal = set_target(KvfsBin, Target),
    PadLen = (?PAGE_SIZE - (byte_size(ElfBin) rem ?PAGE_SIZE)) rem ?PAGE_SIZE,
    Pad = <<0:(PadLen * 8)>>,
    New = ~f"{{OutExe}}.new",
    Total = byte_size(ElfBin) + PadLen + byte_size(KvfsFinal),
    case file:write_file(New, [ElfBin, Pad, KvfsFinal]) of
        ok ->
            case file:change_mode(New, 8#755) of
                ok ->
                    case file:rename(New, OutExe) of
                        ok -> {ok, Total};
                        {error, _} = E -> _ = file:delete(New), E
                    end;
                {error, _} = E -> _ = file:delete(New), E
            end;
        {error, _} = E -> E
    end;
embed(OutExe, ElfBin, KvfsPath, Target) ->
    case file:read_file(KvfsPath) of
        {ok, Bin} -> embed(OutExe, ElfBin, Bin, Target);
        {error, _} = E -> E
    end.

-spec set_target(binary(), non_neg_integer()) -> binary().
set_target(KvfsBin, Target) ->
    Size = byte_size(KvfsBin),
    PrefixLen = Size - 16,
    <<Prefix:PrefixLen/binary, _OldTarget:64/little, Magic:8/binary>> = KvfsBin,
    Magic === ?MAGIC orelse error(bad_kvfs_magic),
    <<Prefix/binary, Target:64/little, Magic/binary>>.

%% -------------------------------------------------------------------
%% Reading / Inspecting a .kvfs file on demand
%% -------------------------------------------------------------------

-spec info(path()) -> {ok, map()} | {error, vfs_error()}.
info(File) ->
    with_open(File, fun(Fd, Base, Meta) ->
        #{image_size := ImgSize, inode_count := InodeCount, inode_off := InodeOff, target := Target, block_size := BS} = Meta,
        {Files, Dirs} = count_inodes(Fd, Base + InodeOff, InodeCount, 0, 0),
        {ok, #{files => Files, dirs => Dirs, size => ImgSize, block_size => BS, target => Target}}
    end).

-spec list(path()) -> {ok, [binary()]} | {error, vfs_error()}.
list(File) -> list(File, <<>>).

-spec list(path(), path()) -> {ok, [binary()]} | {error, vfs_error()}.
list(File, DirPath) ->
    with_open(File, fun(Fd, Base, Meta) ->
        Parts = binary:split(normalize_path(DirPath), <<"/">>, [global, trim_all]),
        case lookup_inode(Fd, Base, Meta, 0, Parts) of
            {ok, {dir, First, Count}} ->
                Names = read_dir_names(Fd, Base, Meta, First, Count),
                {ok, Names};
            {ok, {file, _, _, _, _}} -> {error, enotdir};
            {error, _} = E -> E
        end
    end).

-spec read(path(), path()) -> {ok, binary()} | {error, vfs_error()}.
read(File, TargetPath) ->
    with_open(File, fun(Fd, Base, Meta) ->
        Parts = binary:split(normalize_path(TargetPath), <<"/">>, [global, trim_all]),
        case lookup_inode(Fd, Base, Meta, 0, Parts) of
            {ok, {file, Comp, DataOff, StoredSize, RawSize}} ->
                read_file_data(Fd, Base + DataOff, Comp, StoredSize, RawSize, Meta.block_size);
            {ok, {dir, _, _}} -> {error, eisdir};
            {error, _} = E -> E
        end
    end).

%% -------------------------------------------------------------------
%% Internal: Tree & Compression
%% -------------------------------------------------------------------

-spec insert_tree([binary()], binary(), binary(), map()) -> map().
insert_tree([Name], FullPath, _Bin, Tree) ->
    Dir = maps:get([], Tree, #{}),
    Tree#{[] => Dir#{Name => {file, FullPath}}};
insert_tree(Parts, FullPath, _Bin, Tree) ->
    insert_parts([], Parts, FullPath, Tree).

-spec insert_parts([binary()], [binary()], binary(), map()) -> map().
insert_parts(Parent, [Name], FullPath, Tree) ->
    Dir = maps:get(Parent, Tree, #{}),
    Tree#{Parent => Dir#{Name => {file, FullPath}}};
insert_parts(Parent, [Seg | Rest], FullPath, Tree) ->
    Child = Parent ++ [Seg],
    Dir = maps:get(Parent, Tree, #{}),
    Tree1 = Tree#{Parent => Dir#{Seg => {dir, Child}}},
    Tree2 = case is_map_key(Child, Tree1) of true -> Tree1; false -> Tree1#{Child => #{}} end,
    insert_parts(Child, Rest, FullPath, Tree2).

-spec intern_string(binary(), [binary()], map(), non_neg_integer()) -> {non_neg_integer(), [binary()], map(), non_neg_integer()}.
intern_string(Name, Acc, Map, Off) ->
    case Map of
        #{Name := Existing} -> {Existing, Acc, Map, Off};
        _ -> {Off, [Name | Acc], Map#{Name => Off}, Off + byte_size(Name)}
    end.

-spec encode_payload(binary(), binary(), pos_integer(), boolean()) -> {0 | 1 | 2, binary()}.
encode_payload(_Path, Raw, _BlockSize, false) -> {0, Raw};
encode_payload(Path, Raw, BlockSize, true) ->
    Ext = string:lowercase(filename:extension(Path)),
    Size = byte_size(Raw),
    case Size < 64 orelse Ext in ?RAW_EXTS of
        true -> {0, Raw};
        false when Size =< BlockSize ->
            Z = zlib:compress(Raw),
            case byte_size(Z) * 10 =< Size * 9 of
                true -> {1, Z};
                false -> {0, Raw}
            end;
        false ->
            encode_blocks(Raw, BlockSize)
    end.

-spec encode_blocks(binary(), pos_integer()) -> {0 | 2, binary()}.
encode_blocks(Raw, BlockSize) ->
    Chunks = split_chunks(Raw, BlockSize),
    NumBlocks = length(Chunks),
    TableBytes = NumBlocks * 8,
    {TableRev, DataRev, _EndOff, TotalData} = lists:foldl(fun(Chunk, {TAcc, DAcc, Off, Tot}) ->
        Z = zlib:compress(Chunk),
        CSize = byte_size(Chunk),
        case byte_size(Z) * 10 =< CSize * 9 of
            true ->
                ZSize = byte_size(Z),
                {[<<Off:32/little, ZSize:32/little>> | TAcc], [Z | DAcc], Off + ZSize, Tot + ZSize};
            false ->
                Tagged = CSize bor ?RAW_FLAG,
                {[<<Off:32/little, Tagged:32/little>> | TAcc], [Chunk | DAcc], Off + CSize, Tot + CSize}
        end
    end, {[], [], TableBytes, 0}, Chunks),
    case (TableBytes + TotalData) * 10 =< byte_size(Raw) * 9 of
        true -> {2, iolist_to_binary([lists:reverse(TableRev), lists:reverse(DataRev)])};
        false -> {0, Raw}
    end.

-spec split_chunks(binary(), pos_integer()) -> [binary()].
split_chunks(Bin, BlockSize) when byte_size(Bin) =< BlockSize -> [Bin];
split_chunks(Bin, BlockSize) ->
    <<Chunk:BlockSize/binary, Rest/binary>> = Bin,
    [Chunk | split_chunks(Rest, BlockSize)].

-spec normalize_path(path()) -> binary().
normalize_path(P) ->
    Bin = unicode:characters_to_binary(P),
    Parts = binary:split(Bin, <<"/">>, [global, trim_all]),
    Clean = lists:foldl(fun
        (<<".">>, Acc) -> Acc;
        (<<"..">>, [_ | T]) -> T;
        (<<"..">>, []) -> [];
        (Seg, Acc) -> [Seg | Acc]
    end, [], Parts),
    iolist_to_binary(lists:join(<<"/">>, lists:reverse(Clean))).

-spec to_bin(iodata()) -> binary().
to_bin(B) when is_binary(B) -> B;
to_bin(IO) -> iolist_to_binary(IO).

%% -------------------------------------------------------------------
%% Internal: Demand-loaded reader in Kylix
%% -------------------------------------------------------------------

-spec with_open(path(), (file:io_device, non_neg_integer, map) -> Result) -> Result | {error, vfs_error()} when Result :: term().
with_open(File, Fun) ->
    case file:open(File, [read, binary, raw]) of
        {ok, Fd} ->
            try
                case read_meta(Fd) of
                    {ok, Base, Meta} -> Fun(Fd, Base, Meta);
                    {error, _} = E -> E
                end
            after
                file:close(Fd)
            end;
        {error, _} = E -> E
    end.

-spec read_meta(file:io_device()) -> {ok, non_neg_integer(), map()} | {error, vfs_error()}.
read_meta(Fd) ->
    case file:position(Fd, eof) of
        {ok, FileLen} when FileLen >= 80 ->
            case file:pread(Fd, FileLen - 64, 64) of
                {ok, <<ImgSize:64/little, InodeOff:64/little, InodeCount:32/little, DirCount:32/little,
                        DirOff:64/little, StrOff:64/little, StrSize:64/little, Target:64/little, Magic:8/binary>>}
                        when Magic === ?MAGIC, ImgSize =< FileLen ->
                    Base = FileLen - ImgSize,
                    case file:pread(Fd, Base, 16) of
                        {ok, <<HMagic:8/binary, ?VERSION:32/little, BlockSize:32/little>>} when HMagic === ?MAGIC ->
                            {ok, Base, #{image_size => ImgSize, inode_off => InodeOff, inode_count => InodeCount,
                                dir_count => DirCount, dir_off => DirOff, str_off => StrOff, str_size => StrSize,
                                target => Target, block_size => BlockSize}};
                        _ -> {error, invalid_kvfs_header}
                    end;
                _ -> {error, invalid_kvfs_footer}
            end;
        _ -> {error, invalid_kvfs}
    end.

-spec read_inode(file:io_device(), non_neg_integer(), map(), non_neg_integer()) ->
    {ok, {dir, non_neg_integer(), non_neg_integer()} | {file, non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()}} | {error, vfs_error()}.
read_inode(Fd, Base, #{inode_off := IOff, inode_count := ICount}, Id) when Id < ICount ->
    case file:pread(Fd, Base + IOff + Id * 32, 32) of
        {ok, <<1:8, _:8, _:16, _:32, First:64/little, Count:64/little, _:64>>} -> {ok, {dir, First, Count}};
        {ok, <<0:8, Comp:8, _:16, _:32, DataOff:64/little, Stored:64/little, Raw:64/little>>} -> {ok, {file, Comp, DataOff, Stored, Raw}};
        _ -> {error, invalid_inode}
    end;
read_inode(_, _, _, _) -> {error, enoent}.

-spec lookup_inode(file:io_device(), non_neg_integer(), map(), non_neg_integer(), [binary()]) -> {ok, tuple()} | {error, vfs_error()}.
lookup_inode(Fd, Base, Meta, Id, []) ->
    read_inode(Fd, Base, Meta, Id);
lookup_inode(Fd, Base, Meta, Id, [Seg | Rest]) ->
    case read_inode(Fd, Base, Meta, Id) of
        {ok, {dir, First, Count}} ->
            case find_dir_entry(Fd, Base, Meta, First, First + Count - 1, Seg) of
                {ok, ChildId} -> lookup_inode(Fd, Base, Meta, ChildId, Rest);
                error -> {error, enoent}
            end;
        {ok, {file, _, _, _, _}} -> {error, enotdir};
        {error, _} = E -> E
    end.

%% Binary search over sorted directory entries.
-spec find_dir_entry(file:io_device(), non_neg_integer(), map(), integer(), integer(), binary()) -> {ok, non_neg_integer()} | error.
find_dir_entry(_Fd, _Base, _Meta, Lo, Hi, _Target) when Lo > Hi -> error;
find_dir_entry(Fd, Base, #{dir_off := DOff, str_off := SOff} = Meta, Lo, Hi, Target) ->
    Mid = (Lo + Hi) bsr 1,
    {ok, <<NameOff:32/little, NameLen:16/little, _:16, ChildId:32/little>>} = file:pread(Fd, Base + DOff + Mid * 12, 12),
    {ok, Name} = file:pread(Fd, Base + SOff + NameOff, NameLen),
    if
        Name === Target -> {ok, ChildId};
        Name < Target -> find_dir_entry(Fd, Base, Meta, Mid + 1, Hi, Target);
        true -> find_dir_entry(Fd, Base, Meta, Lo, Mid - 1, Target)
    end.

-spec read_dir_names(file:io_device(), non_neg_integer(), map(), non_neg_integer(), non_neg_integer()) -> [binary()].
read_dir_names(_Fd, _Base, _Meta, _First, 0) -> [];
read_dir_names(Fd, Base, #{dir_off := DOff, str_off := SOff}, First, Count) ->
    {ok, EntriesBin} = file:pread(Fd, Base + DOff + First * 12, Count * 12),
    [begin
        {ok, Name} = file:pread(Fd, Base + SOff + NameOff, NameLen),
        Name
    end || <<NameOff:32/little, NameLen:16/little, _:16, _Child:32/little>> <= EntriesBin].

-spec read_file_data(file:io_device(), non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer(), pos_integer()) -> {ok, binary()} | {error, vfs_error()}.
read_file_data(_Fd, _Off, _Comp, 0, 0, _BS) -> {ok, <<>>};
read_file_data(Fd, Off, 0, Stored, _Raw, _BS) ->
    file:pread(Fd, Off, Stored);
read_file_data(Fd, Off, 1, Stored, _Raw, _BS) ->
    case file:pread(Fd, Off, Stored) of
        {ok, Z} -> {ok, zlib:uncompress(Z)};
        {error, _} = E -> E
    end;
read_file_data(Fd, Off, 2, _Stored, Raw, BS) ->
    NumBlocks = (Raw + BS - 1) div BS,
    case file:pread(Fd, Off, NumBlocks * 8) of
        {ok, Table} ->
            Chunks = [begin
                IsRaw = (SizeField band ?RAW_FLAG) !== 0,
                Len = SizeField band (bnot ?RAW_FLAG),
                {ok, Data} = file:pread(Fd, Off + RelOff, Len),
                case IsRaw of true -> Data; false -> zlib:uncompress(Data) end
            end || <<RelOff:32/little, SizeField:32/little>> <= Table],
            {ok, iolist_to_binary(Chunks)};
        {error, _} = E -> E
    end.

-spec count_inodes(file:io_device(), non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()) -> {non_neg_integer(), non_neg_integer()}.
count_inodes(_Fd, _Off, 0, Files, Dirs) -> {Files, Dirs};
count_inodes(Fd, Off, Rem, Files, Dirs) ->
    {ok, <<Kind:8, _/binary>>} = file:pread(Fd, Off, 1),
    case Kind of
        0 -> count_inodes(Fd, Off + 32, Rem - 1, Files + 1, Dirs);
        _ -> count_inodes(Fd, Off + 32, Rem - 1, Files, Dirs + 1)
    end.

%% Mount a .kvfs image read-only in Linux via /dev/fuse (blocks until unmounted with fusermount3 -u).
-spec mount(path(), path()) -> ok | {error, binary()}.
mount(KvfsFile, MountPoint) ->
    Beam = filename:join([code:root_dir(), ~f"erts-{{erlang:system_info(version)}}", "bin", "beam.smp"]),
    Port = open_port({spawn_executable, unicode:characters_to_list(Beam)}, [
        {args, [~s"--vfs-mount", unicode:characters_to_list(KvfsFile), unicode:characters_to_list(MountPoint)]},
        exit_status, stderr_to_stdout, binary
    ]),
    wait_mount(Port, []).

-spec wait_mount(port(), iodata()) -> ok | {error, binary()}.
wait_mount(Port, Acc) ->
    receive
        {Port, {data, D}} -> wait_mount(Port, [Acc, D]);
        {Port, {exit_status, 0}} -> ok;
        {Port, {exit_status, _}} -> {error, string:trim(iolist_to_binary(Acc))}
    end.
