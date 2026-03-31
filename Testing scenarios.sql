use u_talaga

-- produkt 1: 4
-- produkt 2: 0
-- produkt 3: 25


-- Stan produktów
select ProductID, ProductName, UnitsInStock
from Products
where ProductID in (1,2,3)

-- Tworzymy nowe zamówienie
EXEC sp_CreateNewOrder 1, '2026-02-15', 'Kraków', 'Mickiewicza 12', 'Polska', 0.1, 15;

-- Tabela Orders
select * from Orders
where OrderID = 1007



-- Wstawienie pozycji do tabeli OrderDetails
-- Uruchamia Trigger tg_OrderManager
-- Który uruchamia:
-- ProcessOrdersDetails -> ManageInventoryJIT, Internal_PlanProductProduction -> CalculateMachineSlot
DECLARE @DefaultStatus NVARCHAR(50) = 'Pending'
insert into OrderDetails values
(1, 1007, 10, @DefaultStatus),
(2, 1007, 3,  @DefaultStatus),
(3, 1007, 12, @DefaultStatus)


-- Tabela ProductionOrders
select * from ProductionOrders
where OrderID = 1007

-- Tabela Order Details
select * from OrderDetails
where OrderID = 1007

-- Tabela Orders
select * from Orders
where OrderID = 1007



-- Naturalne rozpoczêcie/zakoñczenie produkcji
EXEC sp_DailyProductionUpdate @AutoFillThreshold = 10, @BatchSize = 10;

-- Tabela ProductionOrders
select * from ProductionOrders
where OrderID = 1007

select * from OrderDetails
where OrderID = 1007


-- Zamykanie aktualnie otwartej produkcji
EXEC sp_FinishProductionOrder @ProductionOrderID = 1076 
EXEC sp_FinishProductionOrder @ProductionOrderID = 1077
EXEC sp_FinishProductionOrder @ProductionOrderID = 1078
EXEC sp_FinishProductionOrder @ProductionOrderID = 1079


-- Na magazynie
select ProductID, ProductName, UnitsInStock
from Products
where ProductID in (1,2,3)

-- Tabela ProductionOrders
select * from ProductionOrders
where OrderID = 1007

-- Tabela OrderDetails
select * from OrderDetails
where OrderID = 1007


-- Otwieranie i zamykanie pozosta³ych 

EXEC sp_HandleAutoStart 


select * from ProductionOrders
where OrderID = 1007


EXEC sp_FinishProductionOrder @ProductionOrderID = 1080
EXEC sp_FinishProductionOrder @ProductionOrderID = 1081
EXEC sp_FinishProductionOrder @ProductionOrderID = 1088

-- Tabela ProductionOrders
select * from ProductionOrders
where OrderID = 1007

-- Stan produktów
select ProductID, ProductName, UnitsInStock
from Products
where ProductID in (1,2,3)

-- Tabela OrderDetails
select * from OrderDetails
where OrderID = 1007


-- Tabela Orders
select * from Orders
where OrderID = 1007


-- Kwota do zap³aty
DECLARE @FullAmount DECIMAL(10,2) = dbo.fn_GetTotalOrderValue(1007);
PRINT 'Pe³na kwota do zap³aty: ' + CAST(@FullAmount AS VARCHAR) + 'z³';


-- Wp³ata
EXEC sp_RegisterPayment @OrderID = 1007, @MethodID = 1, @Amount = 23000

-- Tabela Payments
select * from Payments
where OrderID = 1007

-- Próbujemy wys³aæ
EXEC sp_ShipOrder 1007

-- Kolejna wp³ata i wys³anie
EXEC sp_RegisterPayment @OrderID = 1007, @MethodID = 1, @Amount = 5000
EXEC sp_ShipOrder 1007

-- Tabela Orders
select * from Orders
where OrderID = 1007

-- Stan magazynu
select * from Products
where ProductID in(1,2,3)

--------- KONIEC ZAMÓWIENIA   --------




-- Dzia³anie autofillu
EXEC sp_HandleAutoFill @AutoFillThreshold = 5, @BatchSize = 10


-- ProductionOrders
select * from ProductionOrders

-- Zlecenie na produkcje
EXEC sp_PlanStockProduction @ProductID = 7, @Quantity = 5

-- ProductionOrders
select * from ProductionOrders


--- REJECTED ORDER -----

EXEC sp_CreateNewOrder 5, '2026-01-23', 'Kraków', 'S³owackiego 12', 'Polska', 0.1, 15;

DECLARE @Status NVARCHAR(50) = 'Pending'
insert into OrderDetails values
(11, 1008, 100, @Status), --1009
(12, 1008, 300,  @Status)

select * from OrderDetails
where OrderID = 1008

select * from Orders
where OrderID = 1008

select * from ProductionOrders
where OrderID = 1008


--- CANCEL ORDER  -------

EXEC sp_CreateNewOrder 3, '2026-02-20', 'Kraków', 'Konopnickiej 12', 'Polska', 0.25, 50;

insert into OrderDetails values  --1010
(13, 1009, 50, 'Pending'),
(9, 1009, 70,  'Pending')

select * from ProductionOrders
where OrderID = 1009

select * from OrderDetails
where OrderID = 1009

-- Cancel
EXEC sp_CancelOrder @OrderID = 1009

-- Usuniête wpisy
select * from ProductionOrders
where OrderID = 1009

select * from OrderDetails
where OrderID = 1009

select * from Orders
where OrderID = 1009

