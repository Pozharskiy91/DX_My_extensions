// ============================================================
// ПОЛЬЗОВАТЕЛЬСКИЙ МОДУЛЬ: fl_slave
// Подключается директивой {$I fl_slave} в модуле формы
// "Спецификация", у которой есть подчинённая Detail-форма
// "Состав спецификации".
//
// Логирует:
//   - действия основной формы → текстовый лог в "Изменения"
//   - снимок подчинённой формы "До"    → Таблица_До
//   - снимок подчинённой формы "После" → Таблица_После
//
// Если при сохранении НЕТ изменений ни по основной, ни по
// подчинённой форме — запись в журнал НЕ создаётся.
//
// Если изменения ТОЛЬКО по подчинённой форме — в "Изменения"
// пишутся текущие значения полей основной формы (для идентификации).
//
// В подчинённые таблицы журнала пишутся ОТОБРАЖАЕМЫЕ ЗНАЧЕНИЯ полей
// (не ID). Формат строки: "Поле1: значение1 | Поле2: значение2 | ..."
//
// Запись в журнал отложена через TTimer, чтобы основная форма
// успела вернуться в стабильное состояние после Post.
//
// Подключение:
//   {$I fl_slave}
//   procedure Form_Create;
//   begin
//     InitSlaveLogger;
//   end;
//   begin
//     Form_Create;
//   end.
// ============================================================

const
  FLS_LOG_FORM_NAME    = 'Журнал изменений';
  FLS_LOG_MEMO_FIELD   = 'Изменения';
  FLS_LOG_KEY_FIELD    = 'ID записи';
  FLS_LOG_ACTION_FIELD = 'Действие';
  FLS_LOG_FORM_FIELD   = 'Форма';
  FLS_LOG_RECID_FIELD  = 'ЗаписьID';

  FLS_TRACKED_FIELDS   = 'Изделие;Наименование спецификации';

  FLS_DETAIL_FORM_NAME = 'Состав спецификации';

  FLS_DETAIL_TRACKED_FIELDS =
    'Изготавливаемые компоненты;' +
    'Покупные компоненты;' +
    'Ед. изм.;' +
    'Количество';

  FLS_LOG_TABLE_MEMO_FIELD = 'Значение полей';

type
  TMainFieldSnapshot = record
    FieldName:       String;
    OldDisplayValue: String;
  end;

  TDetailRowSnapshot = record
    Text: String;
  end;

  TPendingLog = record
    ActionType:      String;
    MainLogText:     String;
    FormCaption:     String;
    RecId:           Integer;
    SnapshotsBefore: array of TDetailRowSnapshot;
    SnapshotsAfter:  array of TDetailRowSnapshot;
    Valid:           Boolean;
  end;

  TSlaveLoggerData = record
    Fm:              TdxForm;
    Skip:            Boolean;
    WasInsert:       Boolean;
    MainSnapshots:   array of TMainFieldSnapshot;
    SnapshotsBefore: array of TDetailRowSnapshot;
    SnapshotsAfter:  array of TDetailRowSnapshot;
    OldBeforeEdit:   TNotifyEvent;
    OldBeforePost:   TNotifyEvent;
    OldAfterPost:    TNotifyEvent;
    OldAfterDelete:  TNotifyEvent;
    OldBeforeInsert: TNotifyEvent;
    OldAfterOpen:    TNotifyEvent;
  end;

var
  FLS_LoggerArr:  array of TSlaveLoggerData;
  FLS_PendingLog: TPendingLog;
  FLS_LogTimer:   TTimer;

// ------------------------------------------------------------
// ВСПОМОГАТЕЛЬНЫЕ
// ------------------------------------------------------------

function FLS_FindLoggerData(AForm: TObject): Integer;
var
  i: Integer;
begin
  Result := -1;
  for i := High(FLS_LoggerArr) downto 0 do
    if (FLS_LoggerArr[i].Fm = AForm) and not FLS_LoggerArr[i].Skip then
    begin
      Result := i;
      Exit;
    end;
end;

function FLS_GetRawValue(Fm: TdxForm; const FieldName: String): Variant;
begin
  Result := Null;
  if (Fm = nil) or (FieldName = '') then Exit;
  try
    Result := Fm.Fields[FieldName];
  except
    Result := Null;
  end;
end;

function VarToStrSafe(V: Variant): String;
begin
  Result := '';
  try
    if not VarIsEmpty(V) and not VarIsNull(V) then
      Result := VarToStr(V);
  except
    Result := '';
  end;
end;

function FLS_GetDisplayValue(Fm: TdxForm; const FieldName: String): String;
var
  Comp:   TComponent;
  Lcb:    TdxLookupComboBox;
  KeyVal: Variant;
  SrcFm:  TdxForm;
begin
  Result := '';
  if (Fm = nil) or (FieldName = '') then Exit;

  Comp := nil;
  try
    Comp := Fm.FindComponentByFieldName(FieldName);
  except
    Comp := nil;
  end;

  if (Comp = nil) or not (Comp is TdxLookupComboBox) then
  begin
    Result := VarToStrSafe(FLS_GetRawValue(Fm, FieldName));
    Exit;
  end;

  Lcb := TdxLookupComboBox(Comp);

  KeyVal := FLS_GetRawValue(Fm, FieldName);
  if VarIsNull(KeyVal) or VarIsEmpty(KeyVal) then
  begin
    Result := '';
    Exit;
  end;

  SrcFm := nil;
  try
    SrcFm := TdxForm.Create(Lcb.SourceFormName);
    try
      SrcFm.OpenRecord(KeyVal);
      if SrcFm.RecordCount > 0 then
        Result := VarToStrSafe(SrcFm.Fields[Lcb.SourceFieldName])
      else
        Result := VarToStrSafe(KeyVal);
    except
      Result := VarToStrSafe(KeyVal);
    end;
  except
    Result := VarToStrSafe(KeyVal);
  end;

  if SrcFm <> nil then
  begin
    SrcFm.Close;
    SrcFm.Free;
  end;
end;

// Сравнение двух снимков подчинённой формы
function FLS_DetailSnapshotsEqual(
  const A, B: array of TDetailRowSnapshot): Boolean;
var
  i: Integer;
begin
  Result := False;
  if Length(A) <> Length(B) then Exit;
  for i := 0 to High(A) do
    if A[i].Text <> B[i].Text then Exit;
  Result := True;
end;

// ------------------------------------------------------------
// СНИМОК ОСНОВНОЙ ФОРМЫ
// ------------------------------------------------------------

procedure FLS_TakeMainSnapshot(n: Integer);
var
  Data: TSlaveLoggerData;
  SL:   TStringList;
  i:    Integer;
begin
  Data := FLS_LoggerArr[n];

  SL := TStringList.Create;
  try
    SL.Delimiter       := ';';
    SL.StrictDelimiter := True;
    SL.DelimitedText   := FLS_TRACKED_FIELDS;

    SetLength(Data.MainSnapshots, SL.Count);
    for i := 0 to SL.Count - 1 do
    begin
      Data.MainSnapshots[i].FieldName := Trim(SL[i]);
      Data.MainSnapshots[i].OldDisplayValue :=
        FLS_GetDisplayValue(Data.Fm, Data.MainSnapshots[i].FieldName);
    end;
  finally
    SL.Free;
  end;

  FLS_LoggerArr[n] := Data;
end;

// ------------------------------------------------------------
// СНИМОК ПОДЧИНЁННОЙ ФОРМЫ
// ------------------------------------------------------------

function FLS_TakeDetailSnapshot(Fm: TdxForm): array of TDetailRowSnapshot;
var
  DetailFm: TdxForm;
  Res:      array of TDetailRowSnapshot;
  SL:       TStringList;
  j:        Integer;
  RowText:  String;
  i:        Integer;
  FieldName, FieldValue: String;
begin
  SetLength(Res, 0);

  DetailFm := nil;
  try
    DetailFm := Fm.Forms[FLS_DETAIL_FORM_NAME];
    if DetailFm = nil then
    begin
      Result := Res;
      Exit;
    end;

    if not DetailFm.Opened then
      DetailFm.Open;

    SL := TStringList.Create;
    try
      SL.Delimiter       := ';';
      SL.StrictDelimiter := True;
      SL.DelimitedText   := FLS_DETAIL_TRACKED_FIELDS;

      if DetailFm.RecordCount > 0 then
      begin
        DetailFm.MoveFirst;
        while not DetailFm.EOF do
        begin
          SetLength(Res, Length(Res) + 1);
          j := High(Res);

          RowText := '';
          for i := 0 to SL.Count - 1 do
          begin
            FieldName := Trim(SL[i]);
            if FieldName = '' then Continue;

            FieldValue := FLS_GetDisplayValue(DetailFm, FieldName);

            if RowText <> '' then
              RowText := RowText + ' | ';
            RowText := RowText + FieldName + ': ' + FieldValue;
          end;

          Res[j].Text := RowText;

          DetailFm.MoveNext;
        end;
      end;
    finally
      SL.Free;
    end;
  except
  end;

  Result := Res;
end;

// ------------------------------------------------------------
// ФОРМИРОВАНИЕ ТЕКСТОВОГО ЛОГА
// ------------------------------------------------------------

function FLS_BuildChanges(n: Integer): String;
var
  Data:    TSlaveLoggerData;
  i:       Integer;
  OldStr, NewStr: String;
begin
  Result := '';
  Data := FLS_LoggerArr[n];

  for i := 0 to High(Data.MainSnapshots) do
  begin
    OldStr := Data.MainSnapshots[i].OldDisplayValue;
    NewStr := FLS_GetDisplayValue(Data.Fm, Data.MainSnapshots[i].FieldName);

    if OldStr <> NewStr then
    begin
      if Result <> '' then
        Result := Result + #13#10;
      Result := Result + '  • ' + Data.MainSnapshots[i].FieldName + ':' + #13#10 +
        '    До: "' + OldStr + '"' + #13#10 +
        '    После: "' + NewStr + '"';
    end;
  end;
end;

function FLS_BuildCurrentFields(n: Integer): String;
var
  Data: TSlaveLoggerData;
  SL:   TStringList;
  i:    Integer;
  FieldName, FieldValue: String;
begin
  Result := '';
  Data := FLS_LoggerArr[n];

  SL := TStringList.Create;
  try
    SL.Delimiter       := ';';
    SL.StrictDelimiter := True;
    SL.DelimitedText   := FLS_TRACKED_FIELDS;

    for i := 0 to SL.Count - 1 do
    begin
      FieldName := Trim(SL[i]);
      if FieldName = '' then Continue;
      FieldValue := FLS_GetDisplayValue(Data.Fm, FieldName);
      if Result <> '' then
        Result := Result + #13#10;
      Result := Result + '  • ' + FieldName + ': "' + FieldValue + '"';
    end;
  finally
    SL.Free;
  end;
end;

// ------------------------------------------------------------
// ЗАПОЛНЕНИЕ ПОДЧИНЁННОЙ ФОРМЫ ЖУРНАЛА
// ------------------------------------------------------------

procedure FLS_FillLogDetail(DetailFm: TdxForm;
  Snapshots: array of TDetailRowSnapshot);
var
  j: Integer;
begin
  if (DetailFm = nil) or (Length(Snapshots) = 0) then Exit;

  for j := 0 to High(Snapshots) do
  begin
    try
      DetailFm.Append;
      DetailFm.Fields[FLS_LOG_TABLE_MEMO_FIELD] := Snapshots[j].Text;
      DetailFm.Post;
    except
    end;
  end;
end;

// ------------------------------------------------------------
// ОТЛОЖЕННАЯ ЗАПИСЬ В ЖУРНАЛ
// ------------------------------------------------------------

procedure FLS_DoWriteToLog;
var
  LogFm:        TdxForm;
  DetailBefore: TdxForm;
  DetailAfter:  TdxForm;
begin
  if not FLS_PendingLog.Valid then Exit;

  LogFm := nil;
  try
    LogFm := TdxForm.Create(FLS_LOG_FORM_NAME);
    LogFm.Open;
    LogFm.Append;

    LogFm.Fields[FLS_LOG_KEY_FIELD] := FLS_PendingLog.RecId;
    if FLS_LOG_ACTION_FIELD <> '' then
      LogFm.Fields[FLS_LOG_ACTION_FIELD] := FLS_PendingLog.ActionType;
    if FLS_LOG_FORM_FIELD <> '' then
      LogFm.Fields[FLS_LOG_FORM_FIELD] := FLS_PendingLog.FormCaption;
    if FLS_LOG_RECID_FIELD <> '' then
      LogFm.Fields[FLS_LOG_RECID_FIELD] := FLS_PendingLog.RecId;
    if FLS_LOG_MEMO_FIELD <> '' then
      LogFm.Fields[FLS_LOG_MEMO_FIELD] := FLS_PendingLog.MainLogText;

    DetailBefore := nil;
    DetailAfter  := nil;
    if LogFm.FormCount > 0 then DetailBefore := LogFm.FormByIndex[0];
    if LogFm.FormCount > 1 then DetailAfter  := LogFm.FormByIndex[1];

    if (FLS_PendingLog.ActionType <> 'Создание') and
       (DetailBefore <> nil) and
       (Length(FLS_PendingLog.SnapshotsBefore) > 0) then
      FLS_FillLogDetail(DetailBefore, FLS_PendingLog.SnapshotsBefore);

    if (FLS_PendingLog.ActionType <> 'Удаление') and
       (DetailAfter <> nil) and
       (Length(FLS_PendingLog.SnapshotsAfter) > 0) then
      FLS_FillLogDetail(DetailAfter, FLS_PendingLog.SnapshotsAfter);

    LogFm.Post;
  except
  finally
    if LogFm <> nil then
    begin
      LogFm.Close;
      LogFm.Free;
    end;
    FLS_PendingLog.Valid := False;
    SetLength(FLS_PendingLog.SnapshotsBefore, 0);
    SetLength(FLS_PendingLog.SnapshotsAfter, 0);
  end;
end;

procedure FLS_LogTimerTick(Sender: TObject);
begin
  TTimer(Sender).Enabled := False;
  FLS_DoWriteToLog;
end;

procedure FLS_QueueLog(Fm: TdxForm; const ActionType, MainLogText: String;
  n: Integer);
var
  Data: TSlaveLoggerData;
begin
  Data := FLS_LoggerArr[n];

  FLS_PendingLog.Valid           := True;
  FLS_PendingLog.ActionType      := ActionType;
  FLS_PendingLog.MainLogText     := MainLogText;
  FLS_PendingLog.FormCaption     := Fm.FormCaption;
  FLS_PendingLog.RecId           := Fm.RecId;
  FLS_PendingLog.SnapshotsBefore := Data.SnapshotsBefore;
  FLS_PendingLog.SnapshotsAfter  := Data.SnapshotsAfter;

  if FLS_LogTimer = nil then
  begin
    FLS_LogTimer := TTimer.Create(nil);
    FLS_LogTimer.Interval := 150;
    FLS_LogTimer.OnTimer  := @FLS_LogTimerTick;
  end;
  FLS_LogTimer.Enabled := False;
  FLS_LogTimer.Enabled := True;
end;

// ------------------------------------------------------------
// ОБРАБОТЧИКИ СОБЫТИЙ ФОРМЫ
// ------------------------------------------------------------

procedure FLS_AfterOpen(Sender: TObject);
var
  n:    Integer;
  Data: TSlaveLoggerData;
begin
  n := FLS_FindLoggerData(Sender);
  if n < 0 then Exit;

  Data := FLS_LoggerArr[n];

  if Data.OldAfterOpen <> nil then
  try
    Data.Skip := True;
    try
      Data.OldAfterOpen(Sender);
    except
    end;
  finally
    Data.Skip := False;
  end;

  FLS_TakeMainSnapshot(n);
  Data := FLS_LoggerArr[n];
  Data.SnapshotsBefore := FLS_TakeDetailSnapshot(Data.Fm);
  FLS_LoggerArr[n] := Data;
end;

procedure FLS_BeforeInsert(Sender: TObject);
var
  n:    Integer;
  Data: TSlaveLoggerData;
begin
  n := FLS_FindLoggerData(Sender);
  if n < 0 then Exit;

  Data := FLS_LoggerArr[n];
  Data.WasInsert := True;
  FLS_LoggerArr[n] := Data;

  if Data.OldBeforeInsert <> nil then
  try
    Data.Skip := True;
    try
      Data.OldBeforeInsert(Sender);
    except
    end;
  finally
    Data.Skip := False;
  end;
end;

procedure FLS_BeforeEdit(Sender: TObject);
var
  n:    Integer;
  Data: TSlaveLoggerData;
begin
  n := FLS_FindLoggerData(Sender);
  if n < 0 then Exit;

  Data := FLS_LoggerArr[n];
  Data.WasInsert := False;
  FLS_LoggerArr[n] := Data;

  if Data.OldBeforeEdit <> nil then
  try
    Data.Skip := True;
    try
      Data.OldBeforeEdit(Sender);
    except
    end;
  finally
    Data.Skip := False;
  end;

  // Снимок делаем только если его ещё нет
  if Length(Data.MainSnapshots) = 0 then
  begin
    FLS_TakeMainSnapshot(n);
    Data := FLS_LoggerArr[n];
    Data.SnapshotsBefore := FLS_TakeDetailSnapshot(Data.Fm);
    FLS_LoggerArr[n] := Data;
  end;
end;

procedure FLS_BeforePost(Sender: TObject);
var
  n:    Integer;
  Data: TSlaveLoggerData;
begin
  n := FLS_FindLoggerData(Sender);
  if n < 0 then Exit;

  Data := FLS_LoggerArr[n];
  if Data.OldBeforePost <> nil then
  try
    Data.Skip := True;
    try
      Data.OldBeforePost(Sender);
    except
    end;
  finally
    Data.Skip := False;
  end;
end;

procedure FLS_AfterPost(Sender: TObject);
var
  n:             Integer;
  Data:          TSlaveLoggerData;
  ActionType:    String;
  MainLogText:   String;
  HasChanges:    Boolean;
  DetailChanged: Boolean;
begin
  n := FLS_FindLoggerData(Sender);
  if n < 0 then Exit;

  Data := FLS_LoggerArr[n];

  if Data.WasInsert then
  begin
    ActionType  := 'Создание';
    MainLogText := FLS_BuildCurrentFields(n);
  end
  else
  begin
    ActionType  := 'Редактирование';
    MainLogText := FLS_BuildChanges(n);
  end;

  // Обновляем снимок "После"
  Data.SnapshotsAfter := FLS_TakeDetailSnapshot(Data.Fm);
  FLS_LoggerArr[n] := Data;

  // Проверяем, есть ли изменения
  HasChanges    := False;
  DetailChanged := False;

  if Data.WasInsert then
    HasChanges := True   // создание — всегда есть изменения
  else
  begin
    // 1. Изменения по основной форме?
    if MainLogText <> '' then
      HasChanges := True;

    // 2. Изменения по подчинённой форме?
    if not FLS_DetailSnapshotsEqual(Data.SnapshotsBefore, Data.SnapshotsAfter) then
    begin
      DetailChanged := True;
      HasChanges := True;
    end;

    // Если изменений по основной форме НЕТ, но есть по подчинённой —
    // заполняем MainLogText текущими значениями основной формы
    if DetailChanged and (MainLogText = '') then
      MainLogText := FLS_BuildCurrentFields(n);
  end;

  if HasChanges then
    FLS_QueueLog(Data.Fm, ActionType, MainLogText, n);

  Data.WasInsert := False;
  SetLength(Data.MainSnapshots, 0);
  FLS_LoggerArr[n] := Data;

  if Data.OldAfterPost <> nil then
  try
    Data.Skip := True;
    try
      Data.OldAfterPost(Sender);
    except
    end;
  finally
    Data.Skip := False;
  end;
end;

procedure FLS_AfterDelete(Sender: TObject);
var
  n:           Integer;
  Data:        TSlaveLoggerData;
  MainLogText: String;
begin
  n := FLS_FindLoggerData(Sender);
  if n < 0 then Exit;

  Data := FLS_LoggerArr[n];
  MainLogText := FLS_BuildCurrentFields(n);

  SetLength(Data.SnapshotsAfter, 0);
  FLS_LoggerArr[n] := Data;

  // Удаление — всегда пишем
  FLS_QueueLog(Data.Fm, 'Удаление', MainLogText, n);

  if Data.OldAfterDelete <> nil then
  try
    Data.Skip := True;
    try
      Data.OldAfterDelete(Sender);
    except
    end;
  finally
    Data.Skip := False;
  end;
end;

// ------------------------------------------------------------
// ИНИЦИАЛИЗАЦИЯ / ЗАВЕРШЕНИЕ
// ------------------------------------------------------------

procedure InitSlaveLogger;
var
  Data: TSlaveLoggerData;
  n:    Integer;
begin
  if Self = nil then Exit;
  if FLS_FindLoggerData(Self) >= 0 then Exit;

  Data.Fm              := Self;
  Data.Skip            := False;
  Data.WasInsert       := False;

  Data.OldBeforeEdit   := Self.OnBeforeEdit;
  Data.OldBeforePost   := Self.OnBeforePost;
  Data.OldAfterPost    := Self.OnAfterPost;
  Data.OldAfterDelete  := Self.OnAfterDelete;
  Data.OldBeforeInsert := Self.OnBeforeInsert;
  Data.OldAfterOpen    := Self.OnAfterOpen;

  Self.OnBeforeEdit   := @FLS_BeforeEdit;
  Self.OnBeforePost   := @FLS_BeforePost;
  Self.OnAfterPost    := @FLS_AfterPost;
  Self.OnAfterDelete  := @FLS_AfterDelete;
  Self.OnBeforeInsert := @FLS_BeforeInsert;
  Self.OnAfterOpen    := @FLS_AfterOpen;

  n := Length(FLS_LoggerArr);
  SetLength(FLS_LoggerArr, n + 1);
  FLS_LoggerArr[n] := Data;
end;

procedure DoneSlaveLogger;
var
  n:    Integer;
  Data: TSlaveLoggerData;
begin
  if Self = nil then Exit;
  n := FLS_FindLoggerData(Self);
  if n < 0 then Exit;

  Data := FLS_LoggerArr[n];

  Self.OnBeforeEdit   := Data.OldBeforeEdit;
  Self.OnBeforePost   := Data.OldBeforePost;
  Self.OnAfterPost    := Data.OldAfterPost;
  Self.OnAfterDelete  := Data.OldAfterDelete;
  Self.OnBeforeInsert := Data.OldBeforeInsert;
  Self.OnAfterOpen    := Data.OldAfterOpen;

  SetLength(Data.MainSnapshots, 0);
  SetLength(Data.SnapshotsBefore, 0);
  SetLength(Data.SnapshotsAfter, 0);
  Data.Skip := True;
  FLS_LoggerArr[n] := Data;

  if FLS_LogTimer <> nil then
  begin
    FLS_LogTimer.Enabled := False;
    FLS_LogTimer.Free;
    FLS_LogTimer := nil;
  end;
end;
