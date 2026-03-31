
-- INDEKSY

-- 1. Indeks przyspieszaj¹cy harmonogramowanie produkcji
CREATE NONCLUSTERED INDEX IX_ProductionOrders_Scheduling 
ON ProductionOrders (Status, StartDate, EstimatedCompleteDate);

-- 2. Indeks dla pozycji zamówieñ
CREATE NONCLUSTERED INDEX IX_OrderDetails_Lookup
ON OrderDetails (OrderID, ProductID);

-- 3. Indeks dla nag³ówków zamówieñ
CREATE NONCLUSTERED INDEX IX_Orders_Performance
ON Orders (CustomerID, Status);

-- 4. Indeks dla katalogu produktów
CREATE NONCLUSTERED INDEX IX_Products_Name
ON Products (ProductName);


-- FUNKCJE

GO
CREATE OR ALTER FUNCTION fn_GetItemProductionCost (@ProductID INT, @Quantity INT)
RETURNS DECIMAL(10,2)
AS
BEGIN
    DECLARE @MaterialCost DECIMAL(10,2);
    DECLARE @LaborCost DECIMAL(10,2);

    SELECT @MaterialCost = SUM(c.UnitPrice * pc.QuantityRequired)
    FROM ProductsComponents pc
    JOIN Components c ON pc.ComponentID = c.ComponentID
    WHERE pc.ProductID = @ProductID;

    SELECT @LaborCost = ProductionTime_H * LabourCost_PerHour
    FROM Products
    WHERE ProductID = @ProductID;

    RETURN CAST((ISNULL(@MaterialCost, 0) + ISNULL(@LaborCost, 0)) * @Quantity AS DECIMAL(10,2));
END;



GO
CREATE OR ALTER FUNCTION fn_GetOrderTotalProductionCost (@OrderID INT)
RETURNS DECIMAL(10,2)
AS
BEGIN
    DECLARE @TotalProductionCost DECIMAL(10,2);
    
    SELECT @TotalProductionCost = SUM(dbo.fn_GetItemProductionCost(ProductID, Quantity))
    FROM OrderDetails
    WHERE OrderID = @OrderID;
    
    RETURN ISNULL(@TotalProductionCost, 0);
END;



GO
CREATE OR ALTER FUNCTION fn_GetTotalOrderValue (@OrderID INT)
RETURNS DECIMAL(10,2)
AS
BEGIN
    DECLARE @BaseValue DECIMAL(10,2);
    DECLARE @Discount DECIMAL(4,2);
    DECLARE @Freight DECIMAL(10,2);
    DECLARE @FinalValue DECIMAL(10,2);

    SELECT @BaseValue = SUM(p.UnitPrice * od.Quantity)
    FROM OrderDetails od
    JOIN Products p ON od.ProductID = p.ProductID
    WHERE od.OrderID = @OrderID;

    SELECT 
        @Discount = Discount,
        @Freight = ISNULL(Freight, 0)
    FROM Orders
    WHERE OrderID = @OrderID;

    SET @FinalValue = (@BaseValue * (1 - @Discount)) + @Freight;

    RETURN CAST(ISNULL(@FinalValue, 0) AS DECIMAL(10,2));
END;


-- PROCEDURY

GO
CREATE OR ALTER PROCEDURE sp_ManageInventoryJIT
    @ProductID INT,
    @NeededQty INT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @MinThreshold INT = 15;
    DECLARE @RefillAmount INT = 100; 

    -- Walidacja podstawowa
    IF @ProductID IS NULL OR @NeededQty IS NULL
        THROW 50001, 'Parametry nie mog¹ byæ NULL.', 1;

    IF @NeededQty <= 0
        THROW 50002, 'Liczba produktów musi byæ dodatnia', 1;

    IF NOT EXISTS (SELECT 1 FROM Products WHERE ProductID = @ProductID)
        THROW 50003, 'Produkt nie istnieje.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Dostawa jeœli brakuje do bie¿¹cej produkcji
        UPDATE c
        SET c.UnitsInStock = c.UnitsInStock + (@NeededQty * pc.QuantityRequired)
        FROM Components c
        JOIN ProductsComponents pc ON c.ComponentID = pc.ComponentID
        WHERE pc.ProductID = @ProductID AND c.UnitsInStock < (@NeededQty * pc.QuantityRequired);

        -- Fizyczna rezerwacja surowców
        UPDATE c
        SET c.UnitsInStock = c.UnitsInStock - (@NeededQty * pc.QuantityRequired)
        FROM Components c
        JOIN ProductsComponents pc ON c.ComponentID = pc.ComponentID
        WHERE pc.ProductID = @ProductID;

        -- Utrzymanie zapasu bezpieczeñstwa
        UPDATE c
        SET c.UnitsInStock = c.UnitsInStock + @RefillAmount
        FROM Components c
        JOIN ProductsComponents pc ON c.ComponentID = pc.ComponentID
        WHERE pc.ProductID = @ProductID AND c.UnitsInStock < @MinThreshold;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END;





GO
CREATE OR ALTER PROCEDURE sp_CalculateMachineSlot
    @ProductID INT,
    @SubQty INT,
    @WSID INT,
    @ActualStart DATETIME OUTPUT,
    @EstFinish DATETIME OUTPUT,
    @ExcludePOID INT = NULL
AS
BEGIN
    SET NOCOUNT ON;

    -- Walidacja
    IF @ProductID IS NULL OR @SubQty IS NULL OR @WSID IS NULL
        THROW 50001, 'Parametry wejœciowe nie mog¹ byæ NULL.', 1;

    IF @SubQty <= 0
        THROW 50002, 'Iloœæ musi byæ wiêksza od zera.', 1;

    IF NOT EXISTS (SELECT 1 FROM Products WHERE ProductID = @ProductID)
        THROW 50003, 'Podany ProductID nie istnieje.', 1;

    IF NOT EXISTS (SELECT 1 FROM WorkStations WHERE WorkStationID = @WSID)
        THROW 50004, 'Podany WorkStationID nie istnieje.', 1;


    DECLARE @ProdTime_H DECIMAL(10,2), @LastFinish DATETIME;
    DECLARE @WorkStartHour INT = 6; -- Start: 06:00
    DECLARE @WorkEndHour INT = 22;  -- Koniec: 22:00

    SELECT @ProdTime_H = ProductionTime_H FROM Products WHERE ProductID = @ProductID;

    -- Szukanie kiedy maszyna bêdzie wolna po poprzednich zadaniach
    SELECT @LastFinish = MAX(EstimatedCompleteDate)
    FROM ProductionOrders 
    WHERE WorkStationID = @WSID AND Status <> 'Ready' AND (@ExcludePOID IS NULL OR ProductionOrderID <> @ExcludePOID);

    SET @ActualStart = CASE
        WHEN @LastFinish IS NULL THEN GETDATE()
        WHEN @LastFinish < GETDATE() THEN GETDATE()
        ELSE @LastFinish
    END;

    -- Korekta godziny startu, jeœli wypada poza 06:00-22:00
    IF DATEPART(HOUR, @ActualStart) >= @WorkEndHour
        SET @ActualStart = DATEADD(HOUR, @WorkStartHour, CAST(CAST(DATEADD(DAY, 1, @ActualStart) AS DATE) AS DATETIME));
    IF DATEPART(HOUR, @ActualStart) < @WorkStartHour
        SET @ActualStart = DATEADD(HOUR, @WorkStartHour, CAST(CAST(@ActualStart AS DATE) AS DATETIME));

    -- Obliczanie godzin pracy maszyn do wytworzenia produktu
    DECLARE @HoursLeftToProcess DECIMAL(10,2) = CAST(@SubQty AS DECIMAL) * @ProdTime_H;
    DECLARE @CurrentTime DATETIME = @ActualStart;
    DECLARE @FirstWorkDayFound BIT = 0;

    WHILE @HoursLeftToProcess > 0
    BEGIN
        -- Sprawdzanie dnia roboczego w kalendarzu
        IF EXISTS (SELECT 1 FROM Calendar WHERE DateKey = CAST(@CurrentTime AS DATE) AND IsWorkDay = 1)
        BEGIN
            -- Jeœli to pierwszy znaleziony dzieñ roboczy, ustaw to jako StartDate
            IF @FirstWorkDayFound = 0 
            BEGIN 
                SET @ActualStart = @CurrentTime; 
                SET @FirstWorkDayFound = 1; 
            END

            DECLARE @DayEnd DATETIME = DATEADD(HOUR, @WorkEndHour, CAST(CAST(@CurrentTime AS DATE) AS DATETIME));
            DECLARE @AvailableToday_H DECIMAL(10,2) = DATEDIFF(MINUTE, @CurrentTime, @DayEnd) / 60.0;

            IF @AvailableToday_H > 0
            BEGIN
                IF @AvailableToday_H >= @HoursLeftToProcess
                BEGIN
                    SET @CurrentTime = DATEADD(MINUTE, @HoursLeftToProcess * 60, @CurrentTime);
                    SET @HoursLeftToProcess = 0;
                END
                ELSE
                BEGIN
                    SET @HoursLeftToProcess = @HoursLeftToProcess - @AvailableToday_H;
                    SET @CurrentTime = @DayEnd;
                END
            END
        END

        -- Przeskok na rano nastêpnego dnia
        IF @HoursLeftToProcess > 0
            SET @CurrentTime = DATEADD(HOUR, @WorkStartHour, CAST(CAST(DATEADD(DAY, 1, @CurrentTime) AS DATE) AS DATETIME));
    END

    SET @EstFinish = @CurrentTime;
END;






GO
CREATE OR ALTER PROCEDURE sp_PlanStockProduction
    @ProductID INT,
    @Quantity INT
AS
BEGIN
    SET NOCOUNT ON;

    -- Walidacja
    IF @ProductID IS NULL OR @Quantity IS NULL
        THROW 50001, 'Parametry wejœciowe nie mog¹ byæ NULL.', 1;

    IF @Quantity <= 0
        THROW 50002, 'Iloœæ do zaplanowania musi byæ wiêksza od zera.', 1;

    IF NOT EXISTS (SELECT 1 FROM Products WHERE ProductID = @ProductID)
        THROW 50003, 'Podany produkt nie istnieje.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Rezerwacja komponentów przed planowaniem
        EXEC sp_ManageInventoryJIT @ProductID, @Quantity;

        -- Przygotowanie tabeli do optymalizacji obci¹¿enia maszyn
        DECLARE @MachineAssignments TABLE (WSID INT, CurrentFinish DATETIME, AssignedQty INT DEFAULT 0);
        
        INSERT INTO @MachineAssignments (WSID, CurrentFinish)
        SELECT WorkStationID, ISNULL((SELECT MAX(EstimatedCompleteDate) FROM ProductionOrders WHERE WorkStationID = ws.WorkStationID AND Status <> 'Ready'), GETDATE())
        FROM WorkStations ws;

        DECLARE @TimePerUnit_H DECIMAL(10,2) = (SELECT ProductionTime_H FROM Products WHERE ProductID = @ProductID);
        
        -- Algorytm (rozdzielanie po 1 sztuce)
        DECLARE @i INT = 0;
        WHILE @i < @Quantity
        BEGIN
            DECLARE @BestWSID INT;
            SELECT TOP 1 @BestWSID = WSID FROM @MachineAssignments ORDER BY CurrentFinish ASC;

            UPDATE @MachineAssignments 
            SET AssignedQty = AssignedQty + 1,
                CurrentFinish = DATEADD(MINUTE, (@TimePerUnit_H * 60), CurrentFinish)
            WHERE WSID = @BestWSID;

            SET @i = @i + 1;
        END

        -- Wstawianie zleceñ produkcyjnych z OrderID = NULL
        DECLARE final_cur CURSOR LOCAL FOR SELECT WSID, AssignedQty FROM @MachineAssignments WHERE AssignedQty > 0;
        OPEN final_cur;
        DECLARE @fWSID INT, @fQty INT;
        FETCH NEXT FROM final_cur INTO @fWSID, @fQty;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            DECLARE @CalcStart DATETIME, @CalcFinish DATETIME;
            EXEC sp_CalculateMachineSlot @ProductID, @fQty, @fWSID, @CalcStart OUTPUT, @CalcFinish OUTPUT;

            INSERT INTO ProductionOrders (ProductID, OrderID, WorkStationID, Quantity, ProductionOrderDate, Status, StartDate, EstimatedCompleteDate)
            VALUES (@ProductID, NULL, @fWSID, @fQty, GETDATE(), 'Queued', @CalcStart, @CalcFinish);

            FETCH NEXT FROM final_cur INTO @fWSID, @fQty;
        END
        CLOSE final_cur; DEALLOCATE final_cur;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        IF CURSOR_STATUS('local', 'final_cur') >= 0 BEGIN CLOSE final_cur; DEALLOCATE final_cur;
        END;
        
        THROW;
    END CATCH
END;



GO
CREATE OR ALTER PROCEDURE sp_Internal_PlanProductProduction
    @OrderID INT,
    @ProductID INT,
    @NeededQty INT,
    @MaxProductFinish DATETIME OUTPUT
AS
BEGIN
    SET NOCOUNT ON;

    -- Walidacja
    IF @OrderID IS NULL OR @ProductID IS NULL OR @NeededQty IS NULL
        THROW 50001, 'Parametry nie mog¹ byæ NULL.', 1;

    IF @NeededQty <= 0
        THROW 50002, 'Iloœæ musi byæ wiêksza od zera.', 1;

    IF NOT EXISTS (SELECT 1 FROM Products WHERE ProductID = @ProductID)
        THROW 50004, 'Produkt o podanym ID nie istnieje.', 1;

    -- Sprawdzenie istnienia danych w bazie
    IF NOT EXISTS (SELECT 1 FROM Orders WHERE OrderID = @OrderID)
        THROW 50003, 'Zamówienie o podanym ID nie istnieje.', 1;


    DECLARE @TimePerUnit_H DECIMAL(10,2);
    DECLARE @MachineAssignments TABLE (WSID INT, CurrentFinish DATETIME, AssignedQty INT DEFAULT 0);
    SET @MaxProductFinish = '1900-01-01';

    -- Pobranie normy czasowej
    SELECT @TimePerUnit_H = ProductionTime_H FROM Products WHERE ProductID = @ProductID;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Przygotowanie obci¹¿enia maszyn
        INSERT INTO @MachineAssignments (WSID, CurrentFinish)
        SELECT WorkStationID,
               ISNULL((SELECT MAX(EstimatedCompleteDate) FROM ProductionOrders
                       WHERE WorkStationID = ws.WorkStationID AND Status <> 'Ready'), GETDATE())
        FROM WorkStations ws;

        -- Algorytm (rozdzielanie po 1 sztuce)
        DECLARE @i INT = 0;
        WHILE @i < @NeededQty
        BEGIN
            DECLARE @BestWSID INT;
            SELECT TOP 1 @BestWSID = WSID FROM @MachineAssignments ORDER BY CurrentFinish ASC;

            UPDATE @MachineAssignments
            SET AssignedQty = AssignedQty + 1,
                CurrentFinish = DATEADD(MINUTE, (@TimePerUnit_H * 60), CurrentFinish)
            WHERE WSID = @BestWSID;

            SET @i = @i + 1;
        END

        -- Rezerwacja slotów i wstawianie zleceñ
        DECLARE final_cur CURSOR LOCAL FOR SELECT WSID, AssignedQty FROM @MachineAssignments WHERE AssignedQty > 0;
        OPEN final_cur;
        DECLARE @fWSID INT, @fQty INT;
        FETCH NEXT FROM final_cur INTO @fWSID, @fQty;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            DECLARE @CalcStart DATETIME, @CalcFinish DATETIME;

            -- Wywo³anie silnika obliczeñ czasowych
            EXEC sp_CalculateMachineSlot @ProductID, @fQty, @fWSID, @CalcStart OUTPUT, @CalcFinish OUTPUT;

            IF @CalcFinish > @MaxProductFinish SET @MaxProductFinish = @CalcFinish;

            INSERT INTO ProductionOrders (ProductID, OrderID, WorkStationID, Quantity,
                                        ProductionOrderDate, Status, StartDate, EstimatedCompleteDate)
            VALUES (@ProductID, @OrderID, @fWSID, @fQty, GETDATE(), 'Queued', @CalcStart, @CalcFinish);

            FETCH NEXT FROM final_cur INTO @fWSID, @fQty;
        END
        CLOSE final_cur; 
        DEALLOCATE final_cur;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        IF CURSOR_STATUS('local', 'final_cur') >= 0 
        BEGIN 
            CLOSE final_cur; 
            DEALLOCATE final_cur; 
        END;
        THROW;
    END CATCH
END;





GO
CREATE OR ALTER PROCEDURE sp_ProcessOrderDetails
    @OrderID INT
AS
BEGIN
    SET NOCOUNT ON;

    -- Walidacja
    IF @OrderID IS NULL
        THROW 50001, 'Parametr @OrderID nie mo¿e byæ NULL.', 1;

    IF NOT EXISTS (SELECT 1 FROM Orders WHERE OrderID = @OrderID)
        THROW 50002, 'Zamówienie o podanym ID nie istnieje.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        DECLARE @IsPossible BIT = 1;
        DECLARE @MaxOrderFinish DATETIME = '1900-01-01';
        DECLARE @ReqDate DATETIME;

        SELECT @ReqDate = RequireDate FROM Orders WHERE OrderID = @OrderID;

        -- Kursor przechodz¹cy przez pozycje zamówienia
        DECLARE cur CURSOR LOCAL FOR SELECT ProductID, Quantity FROM OrderDetails WHERE OrderID = @OrderID;
        OPEN cur;
        DECLARE @PID INT, @Qty INT;
        FETCH NEXT FROM cur INTO @PID, @Qty;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            -- Walidacja czy produkt istnieje w tabeli g³ównej
            IF NOT EXISTS (SELECT 1 FROM Products WHERE ProductID = @PID)
                THROW 50003, 'Jeden z produktów w zamówieniu nie istnieje w kartotece Products.', 1;

            DECLARE @InStock INT;
            SELECT @InStock = ISNULL(UnitsInStock, 0) FROM Products WHERE ProductID = @PID;

            IF @Qty > @InStock -- Potrzebna produkcja
            BEGIN
                DECLARE @NeededQty INT = @Qty - @InStock;
                DECLARE @ProductFinish DATETIME;

                -- Wywo³anie logistyki JIT
                EXEC sp_ManageInventoryJIT @PID, @NeededQty;

                -- Wywo³anie planowania produkcji
                EXEC sp_Internal_PlanProductProduction @OrderID, @PID, @NeededQty, @ProductFinish OUTPUT;

                IF @ProductFinish > @MaxOrderFinish SET @MaxOrderFinish = @ProductFinish;
                
                UPDATE OrderDetails SET Status = 'WaitingForAccept' WHERE OrderID = @OrderID AND ProductID = @PID;
            END
            ELSE -- Towar dostêpny w magazynie
            BEGIN
                -- Zmieniamy tylko status na Ready. 
                -- NIE odejmujemy UnitsInStock – zrobi to sp_ShipOrder przy wysy³ce.
                UPDATE OrderDetails SET Status = 'Ready' WHERE OrderID = @OrderID AND ProductID = @PID;
            END
            
            FETCH NEXT FROM cur INTO @PID, @Qty;
        END
        CLOSE cur; DEALLOCATE cur;

        -- Finalna decyzja systemowa
        IF @MaxOrderFinish > @ReqDate SET @IsPossible = 0;

        IF @IsPossible = 1
        BEGIN
            IF EXISTS (SELECT 1 FROM OrderDetails WHERE OrderID = @OrderID AND Status = 'WaitingForAccept')
                UPDATE Orders SET Status = 'Accepted' WHERE OrderID = @OrderID;
            ELSE
                UPDATE Orders SET Status = 'Ready', EndDate = GETDATE() WHERE OrderID = @OrderID;
            
            UPDATE OrderDetails SET Status = 'Scheduled' WHERE OrderID = @OrderID AND Status = 'WaitingForAccept';
        END
        ELSE
        BEGIN
            UPDATE Orders SET Status = 'Rejected' WHERE OrderID = @OrderID;
            UPDATE OrderDetails SET Status = 'Rejected' WHERE OrderID = @OrderID;
            DELETE FROM ProductionOrders WHERE OrderID = @OrderID;
        END

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        IF CURSOR_STATUS('local', 'cur') >= 0 
        BEGIN 
            CLOSE cur; 
            DEALLOCATE cur; 
        END;
        THROW;
    END CATCH
END;






GO
CREATE OR ALTER TRIGGER trg_OrderManager
ON OrderDetails
AFTER INSERT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @OID INT;

    BEGIN TRY
        DECLARE order_cur CURSOR LOCAL FOR SELECT DISTINCT OrderID FROM inserted;
        OPEN order_cur;
        FETCH NEXT FROM order_cur INTO @OID;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            EXEC sp_ProcessOrderDetails @OID;
            
            FETCH NEXT FROM order_cur INTO @OID;
        END

        CLOSE order_cur; 
        DEALLOCATE order_cur;
    END TRY
    BEGIN CATCH
        IF CURSOR_STATUS('local', 'order_cur') >= 0 
        BEGIN 
            CLOSE order_cur; 
            DEALLOCATE order_cur; 
        END;
        THROW;
    END CATCH
END;


GO
CREATE OR ALTER PROCEDURE sp_StartProduction
    @ProductionOrderID INT
AS
BEGIN
    SET NOCOUNT ON;

    -- Walidacja
    IF @ProductionOrderID IS NULL
        THROW 50001, 'Parametr @ProductionOrderID nie mo¿e byæ NULL.', 1;

    IF NOT EXISTS (SELECT 1 FROM ProductionOrders WHERE ProductionOrderID = @ProductionOrderID)
        THROW 50002, 'Zlecenie produkcyjne o podanym ID nie istnieje.', 1;

    DECLARE @OrderID INT, @ProductID INT, @Qty INT, @WSID INT, @CurrentStatus NVARCHAR(50);

    -- Pobieramy dane zlecenia
    SELECT 
        @OrderID = OrderID, 
        @ProductID = ProductID, 
        @Qty = Quantity, 
        @WSID = WorkStationID, 
        @CurrentStatus = Status
    FROM ProductionOrders 
    WHERE ProductionOrderID = @ProductionOrderID;

    IF @CurrentStatus = 'Queued'
    BEGIN
        BEGIN TRY
            BEGIN TRANSACTION;

            -- Przeliczenie nowej daty zakoñczenia 
            DECLARE @NewStart DATETIME, @NewFinish DATETIME;
            EXEC sp_CalculateMachineSlot @ProductID, @Qty, @WSID, @NewStart OUTPUT, @NewFinish OUTPUT, @ProductionOrderID;

            -- Nawet jeœli w planie by³a data jutrzejsza, GETDATE() wstawi moment obecny.
            UPDATE ProductionOrders
            SET Status = 'InProduction',
                StartDate = GETDATE(), -- To gwarantuje, ¿e "z³a data" zniknie
                EstimatedCompleteDate = @NewFinish -- Aktualizacja na realny czas
            WHERE ProductionOrderID = @ProductionOrderID;

            -- Synchronizacja z pozycj¹ zamówienia klienta (jeœli istnieje)
            IF @OrderID IS NOT NULL
            BEGIN
                UPDATE OrderDetails
                SET Status = 'InProduction'
                WHERE OrderID = @OrderID AND ProductID = @ProductID;
            END

            COMMIT TRANSACTION;

            PRINT 'Zlecenie ID ' + CAST(@ProductionOrderID AS VARCHAR) + ' wystartowa³o: ' + CAST(GETDATE() AS VARCHAR);

        END TRY
        BEGIN CATCH
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
            ;THROW;
        END CATCH
    END
END;





GO
CREATE OR ALTER PROCEDURE sp_HandleAutoStart
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @POID INT;

    BEGIN TRY
        -- Kursor wybiera zlecenia do rozpoczêcia na podstawie czasu LUB dostêpnoœci maszyny
        DECLARE start_cursor CURSOR LOCAL FOR
            SELECT po.ProductionOrderID 
            FROM ProductionOrders po
            WHERE po.Status = 'Queued' 
            AND (
                -- Warunek 1: Nadszed³ planowany czas startu
                po.StartDate <= GETDATE() 
                OR 
                -- Warunek 2: Maszyna jest wolna i to zlecenie jest nastêpne w kolejce
                (
                    NOT EXISTS (
                        SELECT 1 FROM ProductionOrders active 
                        WHERE active.WorkStationID = po.WorkStationID 
                        AND active.Status = 'InProduction'
                    )
                    AND po.ProductionOrderID = (
                        SELECT MIN(po2.ProductionOrderID)
                        FROM ProductionOrders po2
                        WHERE po2.WorkStationID = po.WorkStationID 
                        AND po2.Status = 'Queued'
                    )
                )
            );

        OPEN start_cursor;
        FETCH NEXT FROM start_cursor INTO @POID;
        
        WHILE @@FETCH_STATUS = 0
        BEGIN
            EXEC sp_StartProduction @POID;
            
            FETCH NEXT FROM start_cursor INTO @POID;
        END

        CLOSE start_cursor; 
        DEALLOCATE start_cursor;
    END TRY
    BEGIN CATCH
        IF CURSOR_STATUS('local', 'start_cursor') >= 0 
        BEGIN 
            CLOSE start_cursor; 
            DEALLOCATE start_cursor; 
        END;
        THROW;
    END CATCH
END;






GO
CREATE OR ALTER PROCEDURE FinishProductionOrder
    @ProductionOrderID INT
AS
BEGIN
    SET NOCOUNT ON;

    -- Walidacja
    IF @ProductionOrderID IS NULL
        THROW 50001, 'Parametr @ProductionOrderID nie mo¿e byæ NULL.', 1;

    IF NOT EXISTS (SELECT 1 FROM ProductionOrders WHERE ProductionOrderID = @ProductionOrderID)
        THROW 50002, 'Zlecenie produkcyjne o podanym ID nie istnieje.', 1;

    DECLARE @OrderID INT, @ProductID INT, @Qty INT, @CurrentStatus NVARCHAR(50), @CurrentTime DATETIME = GETDATE();

    -- Pobieramy dane zlecenia przed operacj¹
    SELECT 
        @OrderID = OrderID, 
        @ProductID = ProductID, 
        @Qty = Quantity,
        @CurrentStatus = Status
    FROM ProductionOrders 
    WHERE ProductionOrderID = @ProductionOrderID;

    IF @CurrentStatus = 'InProduction'
    BEGIN
        BEGIN TRY
            BEGIN TRANSACTION;

            -- 1. Status zlecenia na Ready
            UPDATE ProductionOrders 
            SET Status = 'Ready' WHERE ProductionOrderID = @ProductionOrderID;

            -- 2. Przyjêcie towaru na magazyn
            UPDATE Products
            SET UnitsInStock = UnitsInStock + @Qty WHERE ProductID = @ProductID;

            -- 3. Logika powi¹zañ z zamówieniem klienta
            IF @OrderID IS NOT NULL
            BEGIN
                -- Czy wszystkie zadania produkcyjne dla tego produktu w tym zamówieniu s¹ ju¿ Ready?
                IF NOT EXISTS (
                    SELECT 1 FROM ProductionOrders 
                    WHERE OrderID = @OrderID AND ProductID = @ProductID AND Status <> 'Ready'
                )
                BEGIN
                    UPDATE OrderDetails 
                    SET Status = 'Ready' WHERE OrderID = @OrderID AND ProductID = @ProductID;
                END

                -- Czy ca³e zamówienie (wszystkie pozycje) jest ju¿ Ready?
                IF NOT EXISTS (
                    SELECT 1 FROM OrderDetails 
                    WHERE OrderID = @OrderID 
                      AND Status <> 'Ready'
                )
                BEGIN
                    UPDATE Orders 
                    SET Status = 'Ready', EndDate = @CurrentTime WHERE OrderID = @OrderID;
                END
            END

            COMMIT TRANSACTION;
        END TRY
        BEGIN CATCH
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
            ;THROW;
        END CATCH
    END
END;


GO
CREATE OR ALTER PROCEDURE sp_HandleAutoFinish
AS
BEGIN
    DECLARE @POID INT;
    DECLARE finish_cursor CURSOR LOCAL FOR
        SELECT ProductionOrderID FROM ProductionOrders
        WHERE Status = 'InProduction' AND EstimatedCompleteDate <= GETDATE();

    OPEN finish_cursor;
    FETCH NEXT FROM finish_cursor INTO @POID;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        EXEC sp_FinishProductionOrder @POID;
        FETCH NEXT FROM finish_cursor INTO @POID;
    END
    CLOSE finish_cursor; DEALLOCATE finish_cursor;
END;



GO
CREATE OR ALTER PROCEDURE sp_HandleAutoFill
    @AutoFillThreshold INT,
    @BatchSize INT
AS
BEGIN
    SET NOCOUNT ON;

    -- Walidacja parametrów
    IF @AutoFillThreshold IS NULL OR @BatchSize IS NULL
        THROW 50001, 'Parametry @AutoFillThreshold i @BatchSize nie mog¹ byæ NULL.', 1;

    IF @BatchSize <= 0
        THROW 50002, 'Wielkoœæ partii (@BatchSize) musi byæ wiêksza od zera.', 1;

    DECLARE @CurrentTime DATETIME = GETDATE();
    DECLARE @IdleWSID INT;

    BEGIN TRY
        -- Kursor wybiera wolne maszyny
        DECLARE idle_bus CURSOR LOCAL FOR
            SELECT WorkStationID FROM WorkStations ws
            WHERE NOT EXISTS (
                SELECT 1 FROM ProductionOrders
                WHERE WorkStationID = ws.WorkStationID 
                AND EstimatedCompleteDate > @CurrentTime 
                AND Status <> 'Ready'
            );

        OPEN idle_bus;
        FETCH NEXT FROM idle_bus INTO @IdleWSID;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            DECLARE @TargetPID INT = NULL;

            -- Wybieramy produkt, który:
            -- 1. Ma stan poni¿ej progu
            -- 2. NIE ma obecnie ¿adnego zlecenia w kolejce lub w produkcji
            SELECT TOP 1 @TargetPID = ProductID 
            FROM Products p
            WHERE UnitsInStock < @AutoFillThreshold 
              AND NOT EXISTS (
                  SELECT 1 FROM ProductionOrders po 
                  WHERE po.ProductID = p.ProductID 
                  AND po.Status IN ('Queued', 'InProduction')
              )
            ORDER BY UnitsInStock ASC;

            -- Jeœli znaleziono produkt wymagaj¹cy uzupe³nienia
            IF @TargetPID IS NOT NULL
            BEGIN
                BEGIN TRANSACTION;

                -- Rezerwacja komponentów i obliczenie terminów
                EXEC sp_ManageInventoryJIT @TargetPID, @BatchSize;

                DECLARE @CalcStart DATETIME, @CalcFinish DATETIME;
                EXEC sp_CalculateMachineSlot @TargetPID, @BatchSize, @IdleWSID, @CalcStart OUTPUT, @CalcFinish OUTPUT;

                -- Wstawienie zlecenia 
                INSERT INTO ProductionOrders (ProductID, OrderID, WorkStationID, Quantity, ProductionOrderDate, Status, StartDate, EstimatedCompleteDate)
                VALUES (@TargetPID, NULL, @IdleWSID, @BatchSize, GETDATE(), 'Queued', @CalcStart, @CalcFinish);

                COMMIT TRANSACTION;
            END

            FETCH NEXT FROM idle_bus INTO @IdleWSID;
        END

        CLOSE idle_bus; 
        DEALLOCATE idle_bus;

    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

        IF CURSOR_STATUS('local', 'idle_bus') >= 0 
        BEGIN 
            CLOSE idle_bus; 
            DEALLOCATE idle_bus; 
        END;
        THROW;
    END CATCH
END;




GO
CREATE OR ALTER PROCEDURE sp_DailyProductionUpdate
    @AutoFillThreshold INT = 15,
    @BatchSize INT = 10
AS
BEGIN
    SET NOCOUNT ON;

    -- Walidacja
    IF @AutoFillThreshold IS NULL OR @BatchSize IS NULL
        THROW 50001, 'Parametry @AutoFillThreshold i @BatchSize nie mog¹ byæ NULL.', 1;

    IF @AutoFillThreshold < 0 OR @BatchSize < 0
        THROW 50002, 'Nieprawid³owe wartoœci parametrów (Threshold < 0 lub BatchSize < 0).', 1;

    BEGIN TRY
        EXEC sp_HandleAutoFinish;
        EXEC sp_HandleAutoStart;
        EXEC sp_HandleAutoFill @AutoFillThreshold, @BatchSize;

    END TRY
    BEGIN CATCH
        ;THROW;
    END CATCH
END;





GO
CREATE OR ALTER PROCEDURE sp_RegisterPayment
    @OrderID INT,
    @MethodID INT,
    @Amount DECIMAL(10, 2)
AS
BEGIN
    SET NOCOUNT ON;

    -- Walidacja
    IF @OrderID IS NULL OR @MethodID IS NULL OR @Amount IS NULL
        THROW 50001, 'Parametry @OrderID, @MethodID i @Amount nie mog¹ byæ NULL.', 1;

    IF @Amount <= 0
        THROW 50002, 'Kwota wp³aty musi byæ wiêksza od zera.', 1;

    DECLARE @CurrentStatus NVARCHAR(50);
    DECLARE @NextID INT;

    SELECT @CurrentStatus = Status FROM Orders WHERE OrderID = @OrderID;


    -- Walidacja
    IF @CurrentStatus IS NULL
        THROW 50003, 'Zamówienie o podanym ID nie istnieje.', 1;

    IF NOT EXISTS (SELECT 1 FROM PaymentMethods WHERE MethodID = @MethodID)
        THROW 50004, 'Podana metoda p³atnoœci (MethodID) nie istnieje w systemie.', 1;

    IF @CurrentStatus NOT IN ('Accepted', 'Ready')
        THROW 50005, 'P³atnoœæ mo¿liwa tylko dla zamówieñ Accepted lub Ready.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        SELECT @NextID = ISNULL(MAX(PaymentID), 0) + 1 FROM Payments WITH (UPDLOCK, HOLDLOCK);

        INSERT INTO Payments (PaymentID, OrderID, MethodID, Amount, PaymentDate)
        VALUES (@NextID, @OrderID, @MethodID, @Amount, GETDATE());

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        ;THROW;
    END CATCH
END;





GO
CREATE OR ALTER PROCEDURE sp_CancelOrder
    @OrderID INT
AS
BEGIN
    SET NOCOUNT ON;

    -- Walidacja
    IF @OrderID IS NULL
        THROW 50001, 'Parametr @OrderID nie mo¿e byæ NULL.', 1;

    DECLARE @CurrentStatus NVARCHAR(50);
    
    -- Pobranie statusu w celu weryfikacji mo¿liwoœci anulowania
    SELECT @CurrentStatus = Status FROM Orders WHERE OrderID = @OrderID;

    -- Czy zamówienie istnieje?
    IF @CurrentStatus IS NULL
        THROW 50002, 'Zamówienie o podanym ID nie istnieje.', 1;

    -- Nie mo¿na anulowaæ zamówienia wys³anego ani ju¿ odrzuconego
    IF @CurrentStatus IN ('Shipped', 'Rejected')
        THROW 50003, 'Nie mo¿na anulowaæ zamówienia w obecnym statusie.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- 2. Usuniêcie powi¹zanych zleceñ produkcyjnych
        DELETE FROM ProductionOrders 
        WHERE OrderID = @OrderID AND Status = 'Queued';

        -- 3. Aktualizacja statusów na Rejected
        UPDATE Orders SET Status = 'Rejected' WHERE OrderID = @OrderID;
        UPDATE OrderDetails SET Status = 'Rejected' WHERE OrderID = @OrderID;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        ;THROW;
    END CATCH
END;








GO
CREATE OR ALTER PROCEDURE sp_ShipOrder
    @OrderID INT
AS
BEGIN
    SET NOCOUNT ON;

    -- Walidacja
    IF @OrderID IS NULL
        THROW 50001, 'Parametr @OrderID nie mo¿e byæ NULL.', 1;

    DECLARE @CurrentStatus NVARCHAR(50);
    DECLARE @TotalPaid DECIMAL(10,2);
    DECLARE @RequiredAmount DECIMAL(10,2);
    DECLARE @City NVARCHAR(50), @Street NVARCHAR(50);

    SELECT 
        @CurrentStatus = Status,
        @City = ShipCity,
        @Street = ShipStreet
    FROM Orders WHERE OrderID = @OrderID;

    -- Walidacja
    IF @CurrentStatus IS NULL
        THROW 50002, 'Zamówienie o podanym ID nie istnieje.', 1;

    IF @CurrentStatus = 'Shipped'
        THROW 50003, 'Zamówienie zosta³o ju¿ wczeœniej wys³ane.', 1;

    IF @CurrentStatus <> 'Ready'
        THROW 50004, 'Zamówienie musi mieæ status Ready, aby zostaæ wys³ane.', 1;

    SELECT @TotalPaid = ISNULL(SUM(Amount), 0) FROM Payments WHERE OrderID = @OrderID;
    
    -- Porównywanie op³acoinej kwoty z ca³¹ kwot¹
    SET @RequiredAmount = dbo.fn_GetTotalOrderValue(@OrderID);

    IF @TotalPaid < @RequiredAmount
        THROW 50005, 'Brak pe³nej wp³aty. Nie mo¿na wys³aæ nieop³aconego towaru.', 1;

    -- Finalizacja procesu wysy³ki
    BEGIN TRY
        BEGIN TRANSACTION;

        -- To jest moment, w którym UnitsInStock realnie maleje
        UPDATE p
        SET p.UnitsInStock = p.UnitsInStock - od.Quantity
        FROM Products p
        JOIN OrderDetails od ON p.ProductID = od.ProductID
        WHERE od.OrderID = @OrderID;

        UPDATE Orders SET Status = 'Shipped' WHERE OrderID = @OrderID;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        ;THROW;
    END CATCH
END;




GO
CREATE OR ALTER PROCEDURE sp_CreateNewOrder
    @CustomerID INT,
    @RequireDate DATETIME,
    @ShipCity NVARCHAR(MAX),
    @ShipStreet NVARCHAR(MAX),
    @ShipCountry NVARCHAR(MAX),
    @Discount DECIMAL(4, 2),
    @Freight DECIMAL(10, 2)
AS
BEGIN
    SET NOCOUNT ON;


    -- Wstawienie nag³ówka zgodnie z kolumnami na schemacie
    INSERT INTO Orders (CustomerID, OrderDate, RequireDate, Status, ShipCity, 
        ShipStreet, ShipCountry, Discount, Freight)
    VALUES (@CustomerID, GETDATE(), @RequireDate, 'Pending', @ShipCity, 
        @ShipStreet, @ShipCountry, @Discount, @Freight);

END;



GO
CREATE OR ALTER PROCEDURE sp_ForceCompleteOrderProduction
    @OrderID INT
AS
BEGIN
    SET NOCOUNT ON;

    IF @OrderID IS NULL
        THROW 50001, 'Parametr @OrderID nie mo¿e byæ NULL.', 1;

    IF NOT EXISTS (SELECT 1 FROM Orders WHERE OrderID = @OrderID)
        THROW 50002, 'Zamówienie o podanym ID nie istnieje.', 1;

    DECLARE @POID INT;

    BEGIN TRY

        -- KROK 1: Wystartowanie wszystkich zleceñ, które s¹ jeszcze w kolejce (Queued)
        DECLARE start_all_cur CURSOR LOCAL FOR
            SELECT ProductionOrderID 
            FROM ProductionOrders 
            WHERE OrderID = @OrderID AND Status = 'Queued';

        OPEN start_all_cur;
        FETCH NEXT FROM start_all_cur INTO @POID;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            EXEC sp_StartProduction @POID;
            FETCH NEXT FROM start_all_cur INTO @POID;
        END

        CLOSE start_all_cur; 
        DEALLOCATE start_all_cur;

        -- KROK 2: Zakoñczenie wszystkich zleceñ, które s¹ w produkcji (InProduction)
        DECLARE finish_all_cur CURSOR LOCAL FOR
            SELECT ProductionOrderID 
            FROM ProductionOrders 
            WHERE OrderID = @OrderID AND Status = 'InProduction';

        OPEN finish_all_cur;
        FETCH NEXT FROM finish_all_cur INTO @POID;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            EXEC sp_FinishProductionOrder @POID;
            FETCH NEXT FROM finish_all_cur INTO @POID;
        END

        CLOSE finish_all_cur; 
        DEALLOCATE finish_all_cur;

    END TRY
    BEGIN CATCH
        IF CURSOR_STATUS('local', 'start_all_cur') >= 0 
        BEGIN 
            CLOSE start_all_cur; DEALLOCATE start_all_cur; 
        END
        IF CURSOR_STATUS('local', 'finish_all_cur') >= 0 
        BEGIN 
            CLOSE finish_all_cur; DEALLOCATE finish_all_cur; 
        END

        ;THROW;
    END CATCH
END;







-- TESTOWANIE BAZY
UPDATE Products
SET UnitsInStock = CASE 
    WHEN ProductID = 1 THEN 5
    WHEN ProductID = 3 THEN 0
    WHEN ProductID = 7 THEN 44
END
WHERE ProductID IN (1, 3, 7);

SELECT ProductID, ProductName, UnitsInStock FROM Products WHERE ProductID = 1 OR
ProductID = 3 OR ProductID = 7;
select * from ProductionOrders


DECLARE @NewOrderID INT;

INSERT INTO Orders (CustomerID, Status, Discount, OrderDate, RequireDate, ShipCity, ShipStreet, ShipCountry, Freight)
VALUES (1, 'Pending', 0.10, GETDATE(), DATEADD(DAY, 7, GETDATE()), 'Warszawa', 'Al. Jerozolimskie 1', 'Polska', 50.00);

SET @NewOrderID = SCOPE_IDENTITY();

-- To wywo³a trigger trg_OrderManager, który uruchomi sp_ProcessOrderDetails
INSERT INTO OrderDetails (OrderID, ProductID, Quantity, Status)
VALUES 
(@NewOrderID, 1, 10, 'Pending'), -- Wymaga produkcji i JIT
(@NewOrderID, 3, 5, 'Pending'),  -- Wymaga produkcji
(@NewOrderID, 7, 2, 'Pending');  -- Powinno pójœæ z magazynu (jeœli stan > 2)

-- 1. Czy statusy w OrderDetails s¹ poprawne? (Ready dla magazynu, Scheduled dla produkcji) [cite: 43, 243, 978, 996]
SELECT ProductID, Quantity, Status FROM OrderDetails WHERE OrderID = @NewOrderID;

-- 2. Czy powsta³y zlecenia produkcyjne i czy Load Balancer rozdzieli³ pracê? [cite: 547, 940, 965]
SELECT ProductionOrderID, ProductID, WorkStationID, Quantity, StartDate, EstimatedCompleteDate 
FROM ProductionOrders 
WHERE OrderID = @NewOrderID;

-- 3. Czy JIT "domówi³" surowce w Components? [cite: 370, 405-406]
SELECT ComponentName, UnitsInStock FROM Components;

SELECT * from ProductionOrders where orderid = 137

-- Symulujemy start produkcji (AutoStart)
EXEC sp_DailyProductionUpdate @AutoFillThreshold = 10, @BatchSize = 5;

-- Sprawdzamy, czy statusy zmieni³y siê na InProduction [cite: 689, 755, 1097]
SELECT Status, COUNT(*) FROM ProductionOrders WHERE OrderID = 136 GROUP BY Status;

SELECT ProductionOrderID, StartDate, Status FROM ProductionOrders WHERE OrderID = 136;

SELECT * FROM OrderDetails WHERE OrderID = 136
select * from ProductionOrders

EXEC sp_ShipOrder @OrderID = 136

-- 1. Obliczamy pe³n¹ kwotê zamówienia dla celów porównawczych [cite: 335, 366]
DECLARE @FullAmount DECIMAL(10,2) = dbo.fn_GetTotalOrderValue(136)
PRINT 'Pe³na kwota do zap³aty: ' + CAST(@FullAmount AS VARCHAR);

-- 2. Rejestrujemy niepe³n¹ wp³atê (np. tylko 100 z³) [cite: 811-812]
-- Wykorzystujemy now¹ wersjê procedury, która przyjmuje @Amount
EXEC sp_RegisterPayment 
    @OrderID = 135,
    @MethodID = 1, 
    @Amount = 100.00; -- Symulacja wp³aty zaliczkowej

-- 3. Próba wysy³ki towaru [cite: 824]
-- Procedura powinna zsumowaæ wp³aty (100.00) i porównaæ z RequiredAmount [cite: 863-864, 894]
EXEC sp_ShipOrder @OrderID = @NewOrderID;




-- U¿ywamy kursora, aby przejœæ przez wszystkie niezakoñczone zlecenia dla testowego zamówienia
DECLARE @CurrentProdID INT;
DECLARE prod_cursor CURSOR FOR 
    SELECT ProductionOrderID 
    FROM ProductionOrders 
    WHERE OrderID = @NewOrderID AND Status <> 'Ready';

OPEN prod_cursor;
FETCH NEXT FROM prod_cursor INTO @CurrentProdID;

WHILE @@FETCH_STATUS = 0
BEGIN
    -- Wywo³anie procedury koñcz¹cej, która aktualizuje magazyn i statusy [cite: 623-625, 630]
    EXEC sp_FinishProductionOrder @ProductionOrderID = @CurrentProdID;
    FETCH NEXT FROM prod_cursor INTO @CurrentProdID;
END

CLOSE prod_cursor;
DEALLOCATE prod_cursor;

-- Sprawdzenie, czy status zamówienia zmieni³ siê na 'Ready' [cite: 615-620, 1174]
SELECT OrderID, Status, EndDate FROM Orders WHERE OrderID = @NewOrderID;




DECLARE @SingleProdOrderID INT;

SELECT TOP 1 @SingleProdOrderID = ProductionOrderID 
FROM ProductionOrders 
WHERE OrderID = 136 AND Status <> 'Ready';

PRINT 'Zamykanie pojedynczego zlecenia ID: ' + CAST(@SingleProdOrderID AS VARCHAR);

-- 2. Wywo³anie procedury koñcz¹cej dla tego jednego zlecenia
EXEC sp_FinishProductionOrder @ProductionOrderID = @SingleProdOrderID;

-- 3. Weryfikacja stanu systemu po czêœciowym zakoñczeniu
-- Sprawdzamy statusy zleceñ (jedno powinno byæ Ready, reszta InProduction/Queued)
SELECT ProductionOrderID, ProductID, Quantity, Status 
FROM ProductionOrders 
WHERE OrderID = 136;

-- Sprawdzamy statusy w pozycjach zamówienia (OrderDetails)
-- Status Ready pojawi siê tu tylko, jeœli zamknêliœmy WSZYSTKIE zlecenia dla danego produktu
SELECT ProductID, Quantity, Status 
FROM OrderDetails 
WHERE OrderID = 136;

-- Sprawdzamy status g³ówny zamówienia (Powinien nadal byæ 'Accepted' lub 'Scheduled')
SELECT OrderID, Status FROM Orders WHERE OrderID = 136;

EXEC sp_DailyProductionUpdate;

-- Teraz sprawdŸ statusy - zlecenia, które mia³y status 'Queued', 
-- a ich StartDate ju¿ min¹³, powinny zmieniæ siê na 'InProduction'
SELECT ProductionOrderID, WorkStationID, Status, StartDate
FROM ProductionOrders 
WHERE OrderID = 136;
GO
DECLARE @CurrentProdID INT;

DECLARE prod_cursor CURSOR FOR 
SELECT ProductionOrderID 
FROM ProductionOrders 
WHERE OrderID = 136 AND Status <> 'Ready';

OPEN prod_cursor;

FETCH NEXT FROM prod_cursor INTO @CurrentProdID;

WHILE @@FETCH_STATUS = 0
BEGIN
    EXEC sp_FinishProductionOrder @ProductionOrderID = @CurrentProdID;
    FETCH NEXT FROM prod_cursor INTO @CurrentProdID;
END

CLOSE prod_cursor;
DEALLOCATE prod_cursor;

SELECT 
    o.OrderID, 
    o.Status AS Status_Zamowienia, 
    o.EndDate,
    (SELECT COUNT(*) FROM ProductionOrders WHERE OrderID = 134 AND Status <> 'Ready') AS Niezakonczone_Zlecenia
FROM Orders o 
WHERE o.OrderID = 136;

DECLARE @FullAmount DECIMAL(10,2) = dbo.fn_GetTotalOrderValue(136);
PRINT 'Pe³na kwota do zap³aty: ' + CAST(@FullAmount AS VARCHAR) + 'z³';

-- 2. Rejestrujemy niepe³n¹ wp³atê (np. tylko 100 z³) [cite: 811-812]
-- Wykorzystujemy now¹ wersjê procedury, która przyjmuje @Amount
EXEC sp_RegisterPayment 
    @OrderID = 136, 
    @MethodID = 1, 
    @Amount = 100.00; -- Symulacja wp³aty zaliczkowej

-- 3. Próba wysy³ki towaru [cite: 824]
-- Procedura powinna zsumowaæ wp³aty (100.00) i porównaæ z RequiredAmount [cite: 863-864, 894]
EXEC sp_ShipOrder @OrderID = 136;


EXEC sp_RegisterPayment 
    @OrderID = 136, @MethodID = 1, @Amount = 500;

SELECT 
    p.PaymentID, 
    p.OrderID, 
    m.Method, 
    p.Amount, 
    p.PaymentDate 
FROM Payments p
JOIN PaymentMethods m ON p.MethodID = m.MethodID
WHERE p.OrderID = 136;

EXEC sp_ShipOrder @OrderID = 136;

EXEC sp_RegisterPayment 
    @OrderID = 136, @MethodID = 1, @Amount = 14830;


EXEC sp_ShipOrder @OrderID = 136;

SELECT 
    OrderID, 
    Status AS Status_Koncowy, 
    OrderDate, 
    EndDate, 
    ShipCity, 
    ShipStreet
FROM Orders 
WHERE OrderID = 136;

EXEC sp_PlanStockProduction @ProductID = 2, @Quantity = 30;

SELECT ProductionOrderID, ProductID, OrderID, WorkStationID, Quantity, Status 
FROM ProductionOrders 
WHERE OrderID IS NULL AND Status = 'Queued';

EXEC sp_DailyProductionUpdate @AutoFillThreshold = 10, @BatchSize = 20;

-- Nowe zlecenia wygenerowane przez system (Auto-Fill)
SELECT ProductionOrderID, ProductID, Quantity, Status, 'Automatyczne uzupe³nienie' as Powód
FROM ProductionOrders 
WHERE OrderID IS NULL;

SELECT ProductID, ProductName, UnitsInStock FROM Products WHERE ProductID = 1 OR
ProductID = 3 OR ProductID = 7;

select * from OrderDetails where orderid = 136
UPDATE Products
SET UnitsInStock = CASE 
    WHEN ProductID = 1 THEN 5
    WHEN ProductID = 3 THEN 0
    WHEN ProductID = 7 THEN 40
END
WHERE ProductID IN (1, 3, 7);

-- KONIEC TESTOWANIA BAZY

-- TWORZENIE WIDOKÓW I SELECTÓW

GO
CREATE OR ALTER VIEW v_ProductionCostAnalysis AS
SELECT 
    p.ProductID,
    p.ProductName,
    pc.CategoryName,
    dbo.fn_GetItemProductionCost(p.ProductID, 1) AS UnitProductionCost,
    YEAR(o.OrderDate) AS SalesYear,
    DATEPART(QUARTER, o.OrderDate) AS SalesQuarter,
    MONTH(o.OrderDate) AS SalesMonth,
    SUM(od.Quantity) AS TotalQtySold,
    SUM(dbo.fn_GetItemProductionCost(p.ProductID, od.Quantity)) AS TotalProductionCost 
FROM Products p
JOIN ProductCategories pc ON p.CategoryID = pc.CategoryID 
LEFT JOIN OrderDetails od ON p.ProductID = od.ProductID
LEFT JOIN Orders o ON od.OrderID = o.OrderID 
WHERE o.Status <> 'Rejected' 
GROUP BY p.ProductID, p.ProductName, pc.CategoryName, 
         YEAR(o.OrderDate), DATEPART(QUARTER, o.OrderDate), MONTH(o.OrderDate);
GO
SELECT 
    SalesYear,
    CategoryName,
    SUM(TotalQtySold) AS RocznaIloscSztuk,
    CAST(SUM(TotalProductionCost) AS DECIMAL(10,2)) AS RocznyKosztProdukcji
FROM v_ProductionCostAnalysis
GROUP BY SalesYear, CategoryName
ORDER BY SalesYear DESC, RocznyKosztProdukcji DESC;

SELECT 
    SalesYear,
    SalesQuarter AS Kwartal,
    CategoryName,
    SUM(TotalQtySold) AS KwartalnaIloscSztuk,
    CAST(SUM(TotalProductionCost) AS DECIMAL(10,2)) AS KwartalnyKosztProdukcji
FROM v_ProductionCostAnalysis
GROUP BY SalesYear, SalesQuarter, CategoryName
ORDER BY SalesYear DESC, SalesQuarter DESC, KwartalnyKosztProdukcji DESC;

SELECT 
    SalesYear,
    SalesMonth AS Miesiac,
    CategoryName,
    SUM(TotalQtySold) AS MiesiecznaIloscSztuk,
    CAST(SUM(TotalProductionCost) AS DECIMAL(10,2)) AS MiesiecznyKosztProdukcji
FROM v_ProductionCostAnalysis
WHERE SalesYear = 2025
GROUP BY SalesYear, SalesMonth, CategoryName
ORDER BY SalesYear DESC, SalesMonth DESC, CategoryName;

SELECT 
    ProductName,
    CategoryName,
    CAST(UnitProductionCost AS DECIMAL(10,2)) AS KosztJednostkowy,
    SUM(TotalQtySold) AS LacznaLiczbaWyprodukowana,
    CAST(SUM(TotalProductionCost) AS DECIMAL(10,2)) AS LacznyNakladFinansowy
FROM v_ProductionCostAnalysis
WHERE SalesYear = 2025 -- Przyk³ad dla konkretnego roku
GROUP BY ProductName, CategoryName, UnitProductionCost
ORDER BY LacznyNakladFinansowy DESC;


SELECT 
    ProductID, 
    ProductName, 
    UnitsInStock AS StanFizyczny,
    CASE 
        WHEN UnitsInStock < 10 THEN 'Niski stan'
        ELSE 'Stan stabilny'
    END AS StatusAlert
FROM Products
ORDER BY ProductID ASC;

SELECT 
    p.ProductID,
    p.ProductName,
    SUM(po.Quantity) AS IloscZaplanowana,
    COUNT(po.ProductionOrderID) AS LiczbaZlecen,
    MIN(po.StartDate) AS NajblizszyStart,
    MAX(po.EstimatedCompleteDate) AS PrzewidywanyKoniec
FROM ProductionOrders po
JOIN Products p ON po.ProductID = p.ProductID
WHERE po.Status IN ('Queued', 'InProduction')
GROUP BY p.ProductID, p.ProductName;

GO

CREATE OR ALTER VIEW v_WarehouseAndPlanning AS
SELECT 
    p.ProductID,
    p.ProductName,
    p.UnitsInStock AS CurrentStock,
    ISNULL((SELECT SUM(po.Quantity) 
            FROM ProductionOrders po 
            WHERE po.ProductID = p.ProductID AND po.Status IN ('Queued', 'InProduction')), 0) AS PlannedProduction,
    (p.UnitsInStock + ISNULL((SELECT SUM(po.Quantity) 
                              FROM ProductionOrders po 
                              WHERE po.ProductID = p.ProductID AND po.Status IN ('Queued', 'InProduction')), 0)) AS TotalProjectedStock
FROM Products p;
GO
SELECT 
    ProductName,
    CurrentStock AS DostepneOdReki,
    PlannedProduction AS WProdukcji,
    TotalProjectedStock AS LacznaDostepnoscWkrotce
FROM v_WarehouseAndPlanning
ORDER BY TotalProjectedStock DESC;
GO
CREATE OR ALTER VIEW v_CustomerSalesIntelligence AS
SELECT 
    c.CustomerID,
    CASE 
        WHEN co.CompanyName IS NOT NULL THEN co.CompanyName 
        ELSE i.FirstName + ' ' + i.LastName 
    END AS CustomerName,
    o.OrderID,
    o.OrderDate,
    p.ProductName,
    od.Quantity,
    o.Discount * 100 AS DiscountPercent,
    dbo.fn_GetTotalOrderValue(o.OrderID) AS OrderValue
FROM Customers c
LEFT JOIN Individuals i ON c.CustomerID = i.CustomerID
LEFT JOIN Companies co ON c.CustomerID = co.CustomerID
JOIN Orders o ON c.CustomerID = o.CustomerID
JOIN OrderDetails od ON o.OrderID = od.OrderID
JOIN Products p ON od.ProductID = p.ProductID;
GO
SELECT 
    CustomerName,
    OrderID,
    OrderDate,
    ProductName,
    Quantity,
    DiscountPercent AS [Rabat %],
    CAST(OrderValue AS DECIMAL(10,2)) AS [Wartoœæ Zamówienia]
FROM v_CustomerSalesIntelligence
ORDER BY CustomerName, OrderDate DESC;

SELECT 
    OrderDate,
    CustomerName,
    OrderID,
    ProductName,
    Quantity,
    OrderValue
FROM v_CustomerSalesIntelligence
WHERE OrderDate >= DATEADD(MONTH, -6, GETDATE())
ORDER BY OrderDate DESC;

SELECT 
    CustomerName,
    COUNT(DISTINCT OrderID) AS LiczbaZamowien,
    SUM(Quantity) AS LacznaLiczbaProduktow,
    CAST(AVG(DiscountPercent) AS DECIMAL(5,2)) AS SredniRabat,
    CAST(SUM(OrderValue) AS DECIMAL(10,2)) AS LacznyPrzychod
FROM v_CustomerSalesIntelligence
GROUP BY CustomerName
ORDER BY LacznyPrzychod DESC;

GO
CREATE OR ALTER VIEW v_ExecutiveDashboard AS
SELECT 
    pc.CategoryName,
    YEAR(o.OrderDate) AS Year,
    MONTH(o.OrderDate) AS Month,
    DATEPART(WEEK, o.OrderDate) AS Week,
    SUM(od.Quantity * p.UnitPrice * (1 - o.Discount)) AS NetSalesValue,
    SUM(dbo.fn_GetItemProductionCost(p.ProductID, od.Quantity)) AS ProductionCosts
FROM OrderDetails od
JOIN Orders o ON od.OrderID = o.OrderID
JOIN Products p ON od.ProductID = p.ProductID
JOIN ProductCategories pc ON p.CategoryID = pc.CategoryID
WHERE o.Status IN ('Accepted', 'Ready', 'Shipped')
GROUP BY pc.CategoryName, YEAR(o.OrderDate), MONTH(o.OrderDate), DATEPART(WEEK, o.OrderDate);
GO
SELECT 
    [Year] AS Rok,
    [Week] AS Tydzien,
    CategoryName AS Kategoria,
    CAST(NetSalesValue AS DECIMAL(10,2)) AS SprzedazNetto,
    CAST(ProductionCosts AS DECIMAL(10,2)) AS KosztyProdukcji,
    CAST(NetSalesValue - ProductionCosts AS DECIMAL(10,2)) AS MarzaBrutto
FROM v_ExecutiveDashboard
ORDER BY [Year] DESC, [Week] DESC, CategoryName;


SELECT 
    [Year] AS Rok,
    [Month] AS Miesiac,
    CategoryName AS Kategoria,
    CAST(SUM(NetSalesValue) AS DECIMAL(10,2)) AS MiesiecznePrzychody,
    CAST(SUM(ProductionCosts) AS DECIMAL(10,2)) AS MiesieczneKoszty,
    CAST(SUM(NetSalesValue - ProductionCosts) AS DECIMAL(10,2)) AS MiesiecznyZysk
FROM v_ExecutiveDashboard
GROUP BY [Year], [Month], CategoryName
ORDER BY [Year] DESC, [Month] DESC, CategoryName;
GO
CREATE OR ALTER VIEW v_ProductionTimeline AS
SELECT 
    po.ProductionOrderID,
    p.ProductName,
    ws.StationName,
    po.Quantity,
    po.Status,
    po.StartDate,
    po.EstimatedCompleteDate,
    DATEDIFF(HOUR, po.StartDate, po.EstimatedCompleteDate) AS LeadTimeHours
FROM ProductionOrders po
JOIN Products p ON po.ProductID = p.ProductID
JOIN WorkStations ws ON po.WorkStationID = ws.WorkStationID;
GO
SELECT 
    CAST(EstimatedCompleteDate AS DATE) AS DataZakonczenia,
    ProductName,
    SUM(Quantity) AS LacznaIloscDoOddania,
    COUNT(ProductionOrderID) AS LiczbaZlecen,
    MAX(EstimatedCompleteDate) AS OstatnieWyjscieZMaszyny
FROM v_ProductionTimeline
WHERE Status IN ('Queued', 'InProduction')
GROUP BY CAST(EstimatedCompleteDate AS DATE), ProductName
ORDER BY DataZakonczenia ASC;

SELECT 
    DATEPART(YEAR, StartDate) AS Rok,
    DATEPART(WEEK, StartDate) AS Tydzien,
    StationName,
    COUNT(ProductionOrderID) AS LiczbaZadan,
    SUM(Quantity) AS SumaProduktow,
    SUM(LeadTimeHours) AS SumarycznyCzasPracy_H
FROM v_ProductionTimeline
WHERE Status <> 'Ready'
GROUP BY DATEPART(YEAR, StartDate), DATEPART(WEEK, StartDate), StationName
ORDER BY Rok, Tydzien, SumarycznyCzasPracy_H DESC;

SELECT 
    ProductionOrderID,
    ProductName,
    StationName,
    Quantity,
    Status,
    FORMAT(StartDate, 'yyyy-MM-dd HH:mm') AS StartProdukcji,
    FORMAT(EstimatedCompleteDate, 'yyyy-MM-dd HH:mm') AS PlanowanyKoniec,
    LeadTimeHours AS CzasTrwania_H
FROM v_ProductionTimeline
WHERE Status IN ('Queued', 'InProduction')
ORDER BY StartDate ASC;