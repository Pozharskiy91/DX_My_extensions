// ============================================================
// ПОЛЬЗОВАТЕЛЬСКИЙ МОДУЛЬ: fl_master (v2.0)
// Подключается директивой {$I fl_master} в модуле ОСНОВНОЙ формы
// (без подчинённых таблиц).
//
// Логирует действия формы в «Журнал изменений»:
//   - Создание       → Добавлена: "значение" (только заполненные поля)
//   - Редактирование → До: "..." / После: "..." (только изменённые непустые поля)
//   - Удаление       → До: "..." / После: Удалена (только заполненные поля)
//
// Пустые значения полей в лог НЕ пишутся.
//
// Поля "ДатаВремя" и "Пользователь" заполняются самой формой
// журнала (значения по умолчанию).
//
// Запись в журнал отложена через TTimer, чтобы основная форма
// успела вернуться в стабильное состояние после Post.
//
// Отличия v2.0 от v1.x (рефакторинг/оптимизация):
//   - Список отслеживаемых полей парсится ОДИН раз (кэш),
//     а не при каждом снимке/формировании лога (TStringList больше
//     не создаётся на каждый вызов).
//   - Общий помощник FLM_CallOld для вызова старых обработчиков
//     с Skip-флагом — вместо повторов try/finally в каждом обработчике.
//   - Логика и формат записей журнала НЕ изменились.
//
// Подключение:
//   {$I fl_master}
//   procedure Form_Create;
//   begin
//     InitMasterLogger;
//   end;
//   begin
//     Form_Create;
//   end.
// ============================================================

const
  // --- Журнал ---
  FLM_LOG_FORM_NAME    = 'Журнал изменений';
  FLM_LOG_MEMO_FIELD   = 'Изменения';
  FLM_LOG_KEY_FIELD    = 'ID записи';
  FLM_LOG_ACTION_FIELD = 'Действие';
  FLM_LOG_FORM_FIELD   = 'Форма';
  FLM_LOG_RECID_FIELD  = 'ЗаписьID';

  // --- Отслеживаемые поля ОСНОВНОЙ формы ---
  // Через ; без пробелов. Для lookup-полей пишется отображаемое значение.
  FLM_TRACKED_FIELDS = 'Полное наименование изделия;Проект;Наименование ТМЦ;Ед. изм.';

type
  TMFieldSnapshot = record
    FieldName:   String;
    OldValueStr: String;
  end;

  TPendingLog = record
    ActionType:  String;
    MainLogText: String;
    FormCaption: String;
    RecId:       Integer;
    Valid:       Boolean;
  end;

  TMasterLoggerData = record
    Fm:              TdxForm;
    Skip:            Boolean;
    WasInsert:       Boolean;
    Snapshots:       array of TMFieldSnapshot;
    OldBeforeEdit:   TNotifyEvent;
    OldBeforePost:   TNotifyEvent;
    OldAfterPost:    TNotifyEvent;
    OldAfterDelete:  TNotifyEvent;
    OldBeforeInsert: TNotifyEvent;
    OldAfterOpen:    TNotifyEvent;
  end;

var
  FLM_LoggerArr:   array of TMasterLoggerData;
  FLM_PendingLog:  TPendingLog;
  FLM_LogTimer:    TTimer;
  FLM_FieldList:   array of String;  // Кэш распарсенных отслеживаемых полей
  FLM_FieldsReady: Boolean;          // Кэш заполнен

// ------------------------------------------------------------
// ВСПОМОГАТЕЛЬНЫЕ
// ------------------------------------------------------------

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

// Читаемое представление значения (по образцу ConvertToStr из loger 3.3.1):
// float без хвоста нулей, дата/время раздельно, boolean как 1/0
function FLM_VarToDisplayStr(V: Variant): String;
begin
  Result := '';
  if VarIsNull(V) or VarIsEmpty(V) then Exit;
  case VarType(V) of
    varInteger: Result := VarToStr(V);
    varBoolean: if V = true then Result := '1' else Result := '0';
    varString:  Result := VarToStr(V);
    varDouble:  Result := FormatFloat('0.####', V);
    varDate:
      if DateToStr(V) = '30.12.1899' then
        Result := TimeToStr(V)
      else
        Result := DateToStr(V);
    else Result := VarToStr(V);
  end;
end;

// Разовый парсинг списка полей (кэш)
procedure FLM_ParseTrackedFields;
var
  SL: TStringList;
  i:  Integer;
begin
  if FLM_FieldsReady then Exit;

  SL := TStringList.Create;
  try
    SL.Delimiter       := ';';
    SL.StrictDelimiter := True;
    SL.DelimitedText   := FLM_TRACKED_FIELDS;

    SetLength(FLM_FieldList, 0);
    for i := 0 to SL.Count - 1 do
      if Trim(SL[i]) <> '' then
      begin
        SetLength(FLM_FieldList, Length(FLM_FieldList) + 1);
        FLM_FieldList[High(FLM_FieldList)] := Trim(SL[i]);
      end;
  finally
    SL.Free;
  end;

  FLM_FieldsReady := True;
end;

function FLM_FindLoggerData(AForm: TObject): Integer;
var
  i: Integer;
begin
  Result := -1;
  for i := High(FLM_LoggerArr) downto 0 do
    if (FLM_LoggerArr[i].Fm = AForm) and not FLM_LoggerArr[i].Skip then
    begin
      Result := i;
      Exit;
    end;
end;

// Вызов старого обработчика с защитой от рекурсии (Skip-флаг)
procedure FLM_CallOld(n: Integer; OldEvent: TNotifyEvent; Sender: TObject);
var
  Data: TMasterLoggerData;
begin
  if OldEvent = nil then Exit;

  Data := FLM_LoggerArr[n];
  Data.Skip := True;
  FLM_LoggerArr[n] := Data;
  try
    try
      OldEvent(Sender);
    except
    end;
  finally
    Data := FLM_LoggerArr[n];
    Data.Skip := False;
    FLM_LoggerArr[n] := Data;
  end;
end;

function FLM_GetRawValue(Fm: TdxForm; const FieldName: String): Variant;
begin
  Result := Null;
  if (Fm = nil) or (FieldName = '') then Exit;
  try
    Result := Fm.Fields[FieldName];
  except
    Result := Null;
  end;
end;

// Отображаемое значение поля (для lookup — через форму-источник)
function FLM_GetFieldDisplayValue(Fm: TdxForm; const FieldName: String): String;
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
    Result := FLM_VarToDisplayStr(FLM_GetRawValue(Fm, FieldName));
    Exit;
  end;

  Lcb := TdxLookupComboBox(Comp);

  KeyVal := FLM_GetRawValue(Fm, FieldName);
  if VarIsNull(KeyVal) or VarIsEmpty(KeyVal) then
    Exit;

  SrcFm := nil;
  try
    SrcFm := TdxForm.Create(Lcb.SourceFormName);
    try
      SrcFm.OpenRecord(KeyVal);
      if SrcFm.RecordCount > 0 then
        Result := FLM_VarToDisplayStr(SrcFm.Fields[Lcb.SourceFieldName])
      else
        Result := FLM_VarToDisplayStr(KeyVal);
    except
      Result := FLM_VarToDisplayStr(KeyVal);
    end;
  except
    Result := FLM_VarToDisplayStr(KeyVal);
  end;

  if SrcFm <> nil then
  begin
    SrcFm.Close;
    SrcFm.Free;
  end;
end;

// ------------------------------------------------------------
// СНИМОК ПОЛЕЙ
// ------------------------------------------------------------

procedure FLM_TakeSnapshot(n: Integer);
var
  Data: TMasterLoggerData;
  i:    Integer;
begin
  FLM_ParseTrackedFields;

  Data := FLM_LoggerArr[n];
  SetLength(Data.Snapshots, Length(FLM_FieldList));
  for i := 0 to High(FLM_FieldList) do
  begin
    Data.Snapshots[i].FieldName   := FLM_FieldList[i];
    Data.Snapshots[i].OldValueStr :=
      FLM_GetFieldDisplayValue(Data.Fm, FLM_FieldList[i]);
  end;
  FLM_LoggerArr[n] := Data;
end;

// ------------------------------------------------------------
// ФОРМИРОВАНИЕ ТЕКСТА ЛОГА
// ------------------------------------------------------------

// Изменённые поля при РЕДАКТИРОВАНИИ: До / После
// Пустые значения (Old="" и New="") НЕ пишутся
function FLM_BuildChanges(n: Integer): String;
var
  Data:    TMasterLoggerData;
  i:       Integer;
  OldStr, NewStr: String;
begin
  Result := '';
  Data := FLM_LoggerArr[n];

  for i := 0 to High(Data.Snapshots) do
  begin
    OldStr := Data.Snapshots[i].OldValueStr;
    NewStr := FLM_GetFieldDisplayValue(Data.Fm, Data.Snapshots[i].FieldName);

    // Если оба пустые — пропускаем
    if (OldStr = '') and (NewStr = '') then
      Continue;

    if OldStr <> NewStr then
    begin
      if Result <> '' then
        Result := Result + #13#10;

      if OldStr = '' then
        Result := Result + 'Добавлена: "' + NewStr + '"'
      else if NewStr = '' then
        Result := Result + 'Удалено: "' + OldStr + '"'
      else
        Result := Result +
          'До: "' + OldStr + '"' + #13#10 +
          'После: "' + NewStr + '"';
    end;
  end;
end;

// Текущие значения всех полей при СОЗДАНИИ
// Пустые значения НЕ пишутся
function FLM_BuildCurrentFields(n: Integer): String;
var
  Data: TMasterLoggerData;
  i:    Integer;
  FieldValue: String;
begin
  Result := '';
  FLM_ParseTrackedFields;
  Data := FLM_LoggerArr[n];

  for i := 0 to High(FLM_FieldList) do
  begin
    FieldValue := FLM_GetFieldDisplayValue(Data.Fm, FLM_FieldList[i]);
    if FieldValue = '' then Continue;

    if Result <> '' then
      Result := Result + #13#10;
    Result := Result + 'Добавлена: "' + FieldValue + '"';
  end;
end;

// Значения полей при УДАЛЕНИИ: До: "..." / После: Удалена
// Пустые значения НЕ пишутся
function FLM_BuildBeforeDelete(n: Integer): String;
var
  Data: TMasterLoggerData;
  i:    Integer;
  FieldValue: String;
begin
  Result := '';
  FLM_ParseTrackedFields;
  Data := FLM_LoggerArr[n];

  for i := 0 to High(FLM_FieldList) do
  begin
    FieldValue := FLM_GetFieldDisplayValue(Data.Fm, FLM_FieldList[i]);
    if FieldValue = '' then Continue;

    if Result <> '' then
      Result := Result + #13#10;
    Result := Result + 'До: "' + FieldValue + '"';
  end;
end;

// ------------------------------------------------------------
// ОТЛОЖЕННАЯ ЗАПИСЬ В ЖУРНАЛ
// ------------------------------------------------------------

procedure FLM_DoWriteToLog;
var
  LogFm: TdxForm;
begin
  if not FLM_PendingLog.Valid then Exit;

  LogFm := nil;
  try
    LogFm := TdxForm.Create(FLM_LOG_FORM_NAME);
    LogFm.Open;
    LogFm.Append;

    LogFm.Fields[FLM_LOG_KEY_FIELD] := FLM_PendingLog.RecId;
    if FLM_LOG_ACTION_FIELD <> '' then
      LogFm.Fields[FLM_LOG_ACTION_FIELD] := FLM_PendingLog.ActionType;
    if FLM_LOG_FORM_FIELD <> '' then
      LogFm.Fields[FLM_LOG_FORM_FIELD] := FLM_PendingLog.FormCaption;
    if FLM_LOG_RECID_FIELD <> '' then
      LogFm.Fields[FLM_LOG_RECID_FIELD] := FLM_PendingLog.RecId;
    if FLM_LOG_MEMO_FIELD <> '' then
      LogFm.Fields[FLM_LOG_MEMO_FIELD] := FLM_PendingLog.MainLogText;

    LogFm.Post;
  except
  finally
    if LogFm <> nil then
    begin
      LogFm.Close;
      LogFm.Free;
    end;
    FLM_PendingLog.Valid := False;
  end;
end;

procedure FLM_LogTimerTick(Sender: TObject);
begin
  TTimer(Sender).Enabled := False;
  FLM_DoWriteToLog;
end;

procedure FLM_QueueLog(Fm: TdxForm; const ActionType, MainLogText: String);
begin
  FLM_PendingLog.Valid       := True;
  FLM_PendingLog.ActionType  := ActionType;
  FLM_PendingLog.MainLogText := MainLogText;
  FLM_PendingLog.FormCaption := Fm.FormCaption;
  FLM_PendingLog.RecId       := Fm.RecId;

  if FLM_LogTimer = nil then
  begin
    FLM_LogTimer := TTimer.Create(nil);
    FLM_LogTimer.Interval := 150;
    FLM_LogTimer.OnTimer  := @FLM_LogTimerTick;
  end;
  FLM_LogTimer.Enabled := False;
  FLM_LogTimer.Enabled := True;
end;

// ------------------------------------------------------------
// ОБРАБОТЧИКИ СОБЫТИЙ ФОРМЫ
// ------------------------------------------------------------

procedure FLM_AfterOpen(Sender: TObject);
var
  n: Integer;
begin
  n := FLM_FindLoggerData(Sender);
  if n < 0 then Exit;

  FLM_CallOld(n, FLM_LoggerArr[n].OldAfterOpen, Sender);
  // Снимок при открытии НЕ делаем: он снимается при входе в
  // редактирование (FLM_BeforeEdit) и относится только к той записи,
  // которую реально правят
end;

procedure FLM_BeforeInsert(Sender: TObject);
var
  n:    Integer;
  Data: TMasterLoggerData;
begin
  n := FLM_FindLoggerData(Sender);
  if n < 0 then Exit;

  Data := FLM_LoggerArr[n];
  Data.WasInsert := True;
  FLM_LoggerArr[n] := Data;

  FLM_CallOld(n, Data.OldBeforeInsert, Sender);
end;

procedure FLM_BeforeEdit(Sender: TObject);
var
  n:    Integer;
  Data: TMasterLoggerData;
begin
  n := FLM_FindLoggerData(Sender);
  if n < 0 then Exit;

  Data := FLM_LoggerArr[n];
  Data.WasInsert := False;
  FLM_LoggerArr[n] := Data;

  FLM_CallOld(n, Data.OldBeforeEdit, Sender);

  // Снимок «До» всегда переснимается заново: он должен относиться
  // ИМЕННО к редактируемой записи, а не к той, что была открыта
  // при открытии формы; при переходе по записям старый снимок
  // относился к другой записи и давал ложные "изменения")
  FLM_TakeSnapshot(n);
end;

procedure FLM_BeforePost(Sender: TObject);
var
  n: Integer;
begin
  n := FLM_FindLoggerData(Sender);
  if n < 0 then Exit;
  FLM_CallOld(n, FLM_LoggerArr[n].OldBeforePost, Sender);
end;

procedure FLM_AfterPost(Sender: TObject);
var
  n:           Integer;
  Data:        TMasterLoggerData;
  ActionType:  String;
  MainLogText: String;
  OldEvent:    TNotifyEvent;
begin
  n := FLM_FindLoggerData(Sender);
  if n < 0 then Exit;

  Data := FLM_LoggerArr[n];

  if Data.WasInsert then
  begin
    ActionType  := 'Создание';
    MainLogText := FLM_BuildCurrentFields(n);
  end
  else
  begin
    ActionType  := 'Редактирование';
    MainLogText := FLM_BuildChanges(n);
  end;

  // Есть изменения: создание всегда пишем, правку — только если текст не пуст
  if Data.WasInsert or (MainLogText <> '') then
    FLM_QueueLog(Data.Fm, ActionType, MainLogText);

  Data.WasInsert := False;
  SetLength(Data.Snapshots, 0);
  OldEvent := Data.OldAfterPost;
  FLM_LoggerArr[n] := Data;

  FLM_CallOld(n, OldEvent, Sender);
end;

procedure FLM_AfterDelete(Sender: TObject);
var
  n:        Integer;
  Data:     TMasterLoggerData;
  OldEvent: TNotifyEvent;
begin
  n := FLM_FindLoggerData(Sender);
  if n < 0 then Exit;

  Data := FLM_LoggerArr[n];
  FLM_QueueLog(Data.Fm, 'Удаление', FLM_BuildBeforeDelete(n));
  OldEvent := Data.OldAfterDelete;
  FLM_LoggerArr[n] := Data;

  FLM_CallOld(n, OldEvent, Sender);
end;

// ------------------------------------------------------------
// ИНИЦИАЛИЗАЦИЯ / ЗАВЕРШЕНИЕ
// ------------------------------------------------------------

procedure InitMasterLogger;
var
  Data: TMasterLoggerData;
  n:    Integer;
begin
  if Self = nil then Exit;
  if FLM_FindLoggerData(Self) >= 0 then Exit;

  Data.Fm              := Self;
  Data.Skip            := False;
  Data.WasInsert       := False;

  Data.OldBeforeEdit   := Self.OnBeforeEdit;
  Data.OldBeforePost   := Self.OnBeforePost;
  Data.OldAfterPost    := Self.OnAfterPost;
  Data.OldAfterDelete  := Self.OnAfterDelete;
  Data.OldBeforeInsert := Self.OnBeforeInsert;
  Data.OldAfterOpen    := Self.OnAfterOpen;

  Self.OnBeforeEdit   := @FLM_BeforeEdit;
  Self.OnBeforePost   := @FLM_BeforePost;
  Self.OnAfterPost    := @FLM_AfterPost;
  Self.OnAfterDelete  := @FLM_AfterDelete;
  Self.OnBeforeInsert := @FLM_BeforeInsert;
  Self.OnAfterOpen    := @FLM_AfterOpen;

  n := Length(FLM_LoggerArr);
  SetLength(FLM_LoggerArr, n + 1);
  FLM_LoggerArr[n] := Data;

  FLM_ParseTrackedFields;
end;

procedure DoneMasterLogger;
var
  n:    Integer;
  Data: TMasterLoggerData;
begin
  if Self = nil then Exit;
  n := FLM_FindLoggerData(Self);
  if n < 0 then Exit;

  Data := FLM_LoggerArr[n];

  Self.OnBeforeEdit   := Data.OldBeforeEdit;
  Self.OnBeforePost   := Data.OldBeforePost;
  Self.OnAfterPost    := Data.OldAfterPost;
  Self.OnAfterDelete  := Data.OldAfterDelete;
  Self.OnBeforeInsert := Data.OldBeforeInsert;
  Self.OnAfterOpen    := Data.OldAfterOpen;

  SetLength(Data.Snapshots, 0);
  Data.Skip := True;
  FLM_LoggerArr[n] := Data;

  if FLM_LogTimer <> nil then
  begin
    FLM_LogTimer.Enabled := False;
    FLM_LogTimer.Free;
    FLM_LogTimer := nil;
  end;
end;
