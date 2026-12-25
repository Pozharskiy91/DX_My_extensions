// ============================================================
// ПОЛЬЗОВАТЕЛЬСКИЙ МОДУЛЬ: fl_slave (v2.1)
// Подключается директивой {$I fl_slave} в модуле формы
// с подчинённой Detail-формой.
//
// Логирует:
//   - действия основной формы → текстовый лог в "Изменения"
//   - снимок подчинённой формы "До"    → Таблица_До
//   - снимок подчинённой формы "После" → Таблица_После
//
// Если при сохранении НЕТ изменений ни по основной, ни по
// подчинённой форме — запись в журнал НЕ создаётся.
//
// При редактировании в "Изменения" добавляется блок идентификации
// записи — значения полей из FLS_ID_FIELDS. Это позволяет определить
// изменённую запись, даже если менялась только подчинённая таблица.
//
// В подчинённые таблицы журнала пишутся ОТОБРАЖАЕМЫЕ ЗНАЧЕНИЯ полей
// (не ID). Формат строки: "Поле1: значение1 | Поле2: значение2 | ..."
//
// Запись в журнал отложена через TTimer, чтобы основная форма
// успела вернуться в стабильное состояние после Post.
//
// Отличия v2.1 от v2.0:
//   - Добавлен список полей идентификации FLS_ID_FIELDS. При
//     редактировании значения этих полей пишутся в "Изменения"
//     перед списком изменённых полей основной формы.
//
// Отличия v2.0 от v1.x (рефакторинг/оптимизация):
//   - Списки отслеживаемых полей (основной и подчинённой формы)
//     парсятся ОДИН раз (кэш), а не при каждом снимке/логе.
//   - Общий помощник FLS_CallOld для вызова старых обработчиков
//     с Skip-флагом.
//   - ИЗМЕНЕНИЕ ПОВЕДЕНИЯ: перемещение строк подчинённой таблицы
//     (изменение порядка при том же составе строк) БОЛЬШЕ НЕ считается
//     изменением — снимки сравниваются без учёта порядка строк.
//   - Формат записей журнала НЕ изменился.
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

  // --- Поля идентификации ОСНОВНОЙ формы ---
  // Через ; без пробелов. При редактировании значения этих полей
  // записываются в "Изменения", чтобы можно было определить запись
  // (в том числе если менялась только подчинённая таблица).
  // Для lookup-полей пишется отображаемое значение.
  FLS_ID_FIELDS = 'Изделие;Наименование спецификации';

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
    Fm:              TdxForm;       // Форма, чью запись логируем
    FormIndex:       Integer;       // Индекс в FLS_LoggerArr
    ActionType:      String;
    MainLogText:     String;
    FormCaption:     String;
    RecId:           Integer;
    WasInsert:       Boolean;
    SnapshotsBefore: array of TDetailRowSnapshot;
    SnapshotsAfter:  array of TDetailRowSnapshot; // Снимается в таймере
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
  FLS_LoggerArr:       array of TSlaveLoggerData;
  FLS_PendingLog:      TPendingLog;
  FLS_LogTimer:        TTimer;
  FLS_FieldList:       array of String;  // Кэш полей основной формы
  FLS_IdFieldList:     array of String;  // Кэш полей идентификации
  FLS_DetailFieldList: array of String;  // Кэш полей подчинённой формы
  FLS_FieldsReady:     Boolean;          // Кэш заполнен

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
function FLS_VarToDisplayStr(V: Variant): String;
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

// Разовый парсинг списков полей (кэш)
procedure FLS_ParseFieldLists;
var
  SL: TStringList;
  i:  Integer;
begin
  if FLS_FieldsReady then Exit;

  SL := TStringList.Create;
  try
    // Поля основной формы
    SL.Delimiter       := ';';
    SL.StrictDelimiter := True;
    SL.DelimitedText   := FLS_TRACKED_FIELDS;
    SetLength(FLS_FieldList, 0);
    for i := 0 to SL.Count - 1 do
      if Trim(SL[i]) <> '' then
      begin
        SetLength(FLS_FieldList, Length(FLS_FieldList) + 1);
        FLS_FieldList[High(FLS_FieldList)] := Trim(SL[i]);
      end;

    // Поля идентификации основной формы
    SL.DelimitedText := FLS_ID_FIELDS;
    SetLength(FLS_IdFieldList, 0);
    for i := 0 to SL.Count - 1 do
      if Trim(SL[i]) <> '' then
      begin
        SetLength(FLS_IdFieldList, Length(FLS_IdFieldList) + 1);
        FLS_IdFieldList[High(FLS_IdFieldList)] := Trim(SL[i]);
      end;

    // Поля подчинённой формы
    SL.DelimitedText := FLS_DETAIL_TRACKED_FIELDS;
    SetLength(FLS_DetailFieldList, 0);
    for i := 0 to SL.Count - 1 do
      if Trim(SL[i]) <> '' then
      begin
        SetLength(FLS_DetailFieldList, Length(FLS_DetailFieldList) + 1);
        FLS_DetailFieldList[High(FLS_DetailFieldList)] := Trim(SL[i]);
      end;
  finally
    SL.Free;
  end;

  FLS_FieldsReady := True;
end;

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

// Вызов старого обработчика с защитой от рекурсии (Skip-флаг)
procedure FLS_CallOld(n: Integer; OldEvent: TNotifyEvent; Sender: TObject);
var
  Data: TSlaveLoggerData;
begin
  if OldEvent = nil then Exit;

  Data := FLS_LoggerArr[n];
  Data.Skip := True;
  FLS_LoggerArr[n] := Data;
  try
    try
      OldEvent(Sender);
    except
    end;
  finally
    Data := FLS_LoggerArr[n];
    Data.Skip := False;
    FLS_LoggerArr[n] := Data;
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
    Result := FLS_VarToDisplayStr(FLS_GetRawValue(Fm, FieldName));
    Exit;
  end;

  Lcb := TdxLookupComboBox(Comp);

  KeyVal := FLS_GetRawValue(Fm, FieldName);
  if VarIsNull(KeyVal) or VarIsEmpty(KeyVal) then
    Exit;

  SrcFm := nil;
  try
    SrcFm := TdxForm.Create(Lcb.SourceFormName);
    try
      SrcFm.OpenRecord(KeyVal);
      if SrcFm.RecordCount > 0 then
        Result := FLS_VarToDisplayStr(SrcFm.Fields[Lcb.SourceFieldName])
      else
        Result := FLS_VarToDisplayStr(KeyVal);
    except
      Result := FLS_VarToDisplayStr(KeyVal);
    end;
  except
    Result := FLS_VarToDisplayStr(KeyVal);
  end;

  if SrcFm <> nil then
  begin
    SrcFm.Close;
    SrcFm.Free;
  end;
end;

// ------------------------------------------------------------
// СНИМОК ОСНОВНОЙ ФОРМЫ
// ------------------------------------------------------------

procedure FLS_TakeMainSnapshot(n: Integer);
var
  Data: TSlaveLoggerData;
  i:    Integer;
begin
  FLS_ParseFieldLists;

  Data := FLS_LoggerArr[n];
  SetLength(Data.MainSnapshots, Length(FLS_FieldList));
  for i := 0 to High(FLS_FieldList) do
  begin
    Data.MainSnapshots[i].FieldName := FLS_FieldList[i];
    Data.MainSnapshots[i].OldDisplayValue :=
      FLS_GetDisplayValue(Data.Fm, FLS_FieldList[i]);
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
  j, i:     Integer;
  RowText, FieldValue: String;
begin
  SetLength(Res, 0);
  FLS_ParseFieldLists;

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

    if DetailFm.RecordCount > 0 then
    begin
      DetailFm.MoveFirst;
      while not DetailFm.EOF do
      begin
        SetLength(Res, Length(Res) + 1);
        j := High(Res);

        RowText := '';
        for i := 0 to High(FLS_DetailFieldList) do
        begin
          FieldValue := FLS_GetDisplayValue(DetailFm, FLS_DetailFieldList[i]);
          if RowText <> '' then
            RowText := RowText + ' | ';
          RowText := RowText + FLS_DetailFieldList[i] + ': ' + FieldValue;
        end;

        Res[j].Text := RowText;
        DetailFm.MoveNext;
      end;
    end;
  except
  end;

  Result := Res;
end;

// ------------------------------------------------------------
// СРАВНЕНИЕ СНИМКОВ ПОДЧИНЁННОЙ ФОРМЫ
// ------------------------------------------------------------

// Состав и значения строк идентичны без учёта ПОРЯДКА строк:
// перемещение строк подчинённой таблицы НЕ считается изменением.
function FLS_DetailSnapshotsEqual(
  const A, B: array of TDetailRowSnapshot): Boolean;
var
  i, j, N: Integer;
  A2, B2:  array of TDetailRowSnapshot;
  Tmp:     TDetailRowSnapshot;
begin
  Result := False;
  N := Length(A);
  if N <> Length(B) then Exit;
  if N = 0 then
  begin
    Result := True;
    Exit;
  end;

  SetLength(A2, N);
  SetLength(B2, N);
  for i := 0 to N - 1 do
  begin
    A2[i] := A[i];
    B2[i] := B[i];
  end;

  // Сортировка обеих копий по тексту строки (порядок не важен)
  for i := 0 to N - 2 do
    for j := 0 to N - 2 - i do
    begin
      if A2[j].Text > A2[j + 1].Text then
      begin
        Tmp := A2[j]; A2[j] := A2[j + 1]; A2[j + 1] := Tmp;
      end;
      if B2[j].Text > B2[j + 1].Text then
      begin
        Tmp := B2[j]; B2[j] := B2[j + 1]; B2[j + 1] := Tmp;
      end;
    end;

  for i := 0 to N - 1 do
    if A2[i].Text <> B2[i].Text then Exit;

  Result := True;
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
  i:    Integer;
  FieldValue: String;
begin
  Result := '';
  FLS_ParseFieldLists;
  Data := FLS_LoggerArr[n];

  for i := 0 to High(FLS_FieldList) do
  begin
    FieldValue := FLS_GetDisplayValue(Data.Fm, FLS_FieldList[i]);
    if Result <> '' then
      Result := Result + #13#10;
    Result := Result + '  • ' + FLS_FieldList[i] + ': "' + FieldValue + '"';
  end;
end;

// Значения полей идентификации записи (FLS_ID_FIELDS)
function FLS_BuildIdentifier(n: Integer): String;
var
  Data: TSlaveLoggerData;
  i:    Integer;
  FieldValue: String;
begin
  Result := '';
  FLS_ParseFieldLists;
  if Length(FLS_IdFieldList) = 0 then Exit;

  Data := FLS_LoggerArr[n];
  Result := 'Идентификация записи:';
  for i := 0 to High(FLS_IdFieldList) do
  begin
    FieldValue := FLS_GetDisplayValue(Data.Fm, FLS_IdFieldList[i]);
    Result := Result + #13#10 + '  • ' + FLS_IdFieldList[i] + ': "' + FieldValue + '"';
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
  DetailChanged, HasChanges: Boolean;
  IdText:       String;
begin
  if not FLS_PendingLog.Valid then Exit;

  // Снимок «После» делаем ЗДЕСЬ (в таймере, через 150 мс после Post):
  // к этому моменту DX уже применил удаления/добавления строк
  // подчинённой таблицы и таблица в стабильном состоянии
  FLS_PendingLog.SnapshotsAfter := FLS_TakeDetailSnapshot(FLS_PendingLog.Fm);

  // Есть ли изменения по подчинённой таблице (порядок строк НЕ учитывается)
  DetailChanged := not FLS_DetailSnapshotsEqual(FLS_PendingLog.SnapshotsBefore,
                                                FLS_PendingLog.SnapshotsAfter);

  // При редактировании в "Изменения" добавляем идентификацию записи:
  // она нужна и при изменении полей основной формы, и когда менялась
  // только подчинённая таблица
  if FLS_PendingLog.ActionType = 'Редактирование' then
  begin
    if DetailChanged or (Trim(FLS_PendingLog.MainLogText) <> '') then
    begin
      IdText := FLS_BuildIdentifier(FLS_PendingLog.FormIndex);
      if IdText <> '' then
      begin
        if Trim(FLS_PendingLog.MainLogText) <> '' then
          FLS_PendingLog.MainLogText :=
            IdText + #13#10 + #13#10 + FLS_PendingLog.MainLogText
        else
          FLS_PendingLog.MainLogText := IdText;
      end;
    end;
  end;

  HasChanges := FLS_PendingLog.WasInsert
                or (Trim(FLS_PendingLog.MainLogText) <> '')
                or DetailChanged;

  if not HasChanges then
  begin
    // Изменений нет — запись не создаём
    FLS_PendingLog.Valid := False;
    SetLength(FLS_PendingLog.SnapshotsBefore, 0);
    SetLength(FLS_PendingLog.SnapshotsAfter, 0);
    Exit;
  end;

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
  FLS_PendingLog.Fm              := Fm;
  FLS_PendingLog.FormIndex       := n;
  FLS_PendingLog.ActionType      := ActionType;
  FLS_PendingLog.MainLogText     := MainLogText;
  FLS_PendingLog.FormCaption     := Fm.FormCaption;
  FLS_PendingLog.RecId           := Fm.RecId;
  FLS_PendingLog.WasInsert       := Data.WasInsert;
  FLS_PendingLog.SnapshotsBefore := Data.SnapshotsBefore;
  // SnapshotsAfter снимается позже — в таймере (FLS_DoWriteToLog)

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
  n:        Integer;
  OldEvent: TNotifyEvent;
begin
  n := FLS_FindLoggerData(Sender);
  if n < 0 then Exit;

  OldEvent := FLS_LoggerArr[n].OldAfterOpen;

  FLS_CallOld(n, OldEvent, Sender);

  // Снимок при открытии НЕ делаем: «До» снимается при входе в
  // редактирование (FLS_BeforeEdit) и относится только к той записи,
  // которую реально правят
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

  FLS_CallOld(n, Data.OldBeforeInsert, Sender);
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

  FLS_CallOld(n, Data.OldBeforeEdit, Sender);

  // Снимок «До» всегда переснимается заново: он должен относиться
  // ИМЕННО к редактируемой записи, а не к той, что была открыта
  // при открытии формы (иначе при переходе по записям в лог попадают
  // чужие строки подчинённой таблицы)
  FLS_TakeMainSnapshot(n);
  Data := FLS_LoggerArr[n];
  Data.SnapshotsBefore := FLS_TakeDetailSnapshot(Data.Fm);
  FLS_LoggerArr[n] := Data;
end;

procedure FLS_BeforePost(Sender: TObject);
var
  n: Integer;
begin
  n := FLS_FindLoggerData(Sender);
  if n < 0 then Exit;
  FLS_CallOld(n, FLS_LoggerArr[n].OldBeforePost, Sender);
end;

procedure FLS_AfterPost(Sender: TObject);
var
  n:           Integer;
  Data:        TSlaveLoggerData;
  ActionType:  String;
  MainLogText: String;
  OldEvent:    TNotifyEvent;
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

  // Снимок «После» и решение о записи — в таймере (FLS_DoWriteToLog),
  // когда DX завершит применение удалений/добавлений строк подчинённой таблицы
  FLS_QueueLog(Data.Fm, ActionType, MainLogText, n);

  Data.WasInsert := False;
  SetLength(Data.MainSnapshots, 0);
  OldEvent := Data.OldAfterPost;
  FLS_LoggerArr[n] := Data;

  FLS_CallOld(n, OldEvent, Sender);
end;

procedure FLS_AfterDelete(Sender: TObject);
var
  n:        Integer;
  Data:     TSlaveLoggerData;
  OldEvent: TNotifyEvent;
begin
  n := FLS_FindLoggerData(Sender);
  if n < 0 then Exit;

  Data := FLS_LoggerArr[n];
  FLS_QueueLog(Data.Fm, 'Удаление', FLS_BuildCurrentFields(n), n);

  SetLength(Data.SnapshotsAfter, 0);
  OldEvent := Data.OldAfterDelete;
  FLS_LoggerArr[n] := Data;

  FLS_CallOld(n, OldEvent, Sender);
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

  FLS_ParseFieldLists;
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
