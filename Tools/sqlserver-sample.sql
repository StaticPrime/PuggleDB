-- The pug shop: PuggleDB's sample SQL Server databases, for the SQL Server self-test and screenshots against a real
-- server. They hold what the made-up server of the app's main self-test holds (App/SampleSQLServer+Base.swift and
-- App/SampleSQLServer+Table.swift), so checks see the same tables, keys and rows on both.
--
-- Run it as one script, a batch at each GO, on SQL Server 2017 or later (not Azure SQL Database, which has no USE). It
-- drops pugshop and analytics when they're there, ending every connection to them first, and makes them again, so it
-- can run any number of times; it takes a second or two. Dates are written as ISO 8601, which reads the same under
-- every language and DATEFORMAT, and the file is plain ASCII (the two curly apostrophes in its values are NCHAR(8217)),
-- so it loads the same whatever code page it's read in.
--
-- What's in it:
--   pugshop:   dbo.Customers (5), dbo.Orders (5; a foreign key, a check, a filtered index and an audit trigger),
--              dbo.OrderLines, dbo.Products (5), the dbo.ActiveCustomers view, the dbo.OrderNumbers sequence, the
--              dbo.Pets synonym, the dbo.usp_PlaceOrder procedure and the dbo.fn_OrderTotal and dbo.fn_CustomerOrders
--              functions; sales.Invoices, system-versioned with sales.InvoicesHistory; audit.Changes.
--   analytics: dbo.PageViews, dbo.StoreVisits (3; no key, and a computed column) and dbo.Prices (2; system-versioned,
--              with its period columns shown).

-- What filtered indexes, computed columns and the modules need, whatever the connection started with.
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_PADDING ON;
SET ANSI_WARNINGS ON;
SET ARITHABORT ON;
SET CONCAT_NULL_YIELDS_NULL ON;
SET NUMERIC_ROUNDABORT OFF;
SET NOCOUNT ON;
GO

-- The databases, made again

USE master;
GO
IF DB_ID(N'pugshop') IS NOT NULL
BEGIN
    ALTER DATABASE pugshop SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE pugshop;
END;
IF DB_ID(N'analytics') IS NOT NULL
BEGIN
    ALTER DATABASE analytics SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE analytics;
END;
GO
CREATE DATABASE pugshop;
GO
CREATE DATABASE analytics;
GO

-- pugshop: schemas

USE pugshop;
GO
CREATE SCHEMA audit AUTHORIZATION dbo;
GO
CREATE SCHEMA sales AUTHORIZATION dbo;
GO
EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'Invoices and what was paid',
    @level0type = N'SCHEMA', @level0name = N'sales';
GO

-- pugshop: tables

CREATE TABLE dbo.Customers (
    CustomerID int IDENTITY(1,1) NOT NULL,
    Name nvarchar(100) NOT NULL,
    Email nvarchar(254) NULL,
    City nvarchar(60) NULL,
    CreatedAt datetime2(7) NOT NULL CONSTRAINT DF_Customers_CreatedAt DEFAULT (sysutcdatetime()),
    RowVersion rowversion NOT NULL,
    CONSTRAINT PK_Customers PRIMARY KEY CLUSTERED (CustomerID),
    CONSTRAINT UQ_Customers_Email UNIQUE NONCLUSTERED (Email)
);
EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'Everyone who has bought something',
    @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'Customers';

CREATE TABLE dbo.Products (
    ProductID int IDENTITY(1,1) NOT NULL,
    Name nvarchar(100) NOT NULL,
    Price money NOT NULL,
    InStock bit NOT NULL CONSTRAINT DF_Products_InStock DEFAULT ((1)),
    CONSTRAINT PK_Products PRIMARY KEY CLUSTERED (ProductID)
);

CREATE TABLE dbo.Orders (
    OrderID int IDENTITY(1,1) NOT NULL,
    CustomerID int NOT NULL,
    OrderedAt datetime2(7) NOT NULL CONSTRAINT DF_Orders_OrderedAt DEFAULT (sysutcdatetime()),
    Status nvarchar(20) NOT NULL CONSTRAINT DF_Orders_Status DEFAULT (N'new'),
    Total decimal(10,2) NOT NULL CONSTRAINT DF_Orders_Total DEFAULT ((0)),
    Note nvarchar(max) NULL,
    CONSTRAINT PK_Orders PRIMARY KEY CLUSTERED (OrderID) WITH (DATA_COMPRESSION = PAGE),
    CONSTRAINT FK_Orders_Customers FOREIGN KEY (CustomerID) REFERENCES dbo.Customers (CustomerID)
        ON UPDATE NO ACTION ON DELETE NO ACTION,
    CONSTRAINT CK_Orders_Total CHECK (Total >= 0)
);
CREATE NONCLUSTERED INDEX IX_Orders_CustomerID ON dbo.Orders (CustomerID) INCLUDE (OrderedAt, Total);
CREATE NONCLUSTERED INDEX IX_Orders_Open ON dbo.Orders (Status) WHERE Status <> N'shipped';
EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'What the courier should know',
    @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'Orders',
    @level2type = N'COLUMN', @level2name = N'Note';

CREATE TABLE dbo.OrderLines (
    OrderID int NOT NULL,
    LineNumber int NOT NULL,
    ProductID int NOT NULL,
    Quantity int NOT NULL CONSTRAINT DF_OrderLines_Quantity DEFAULT ((1)),
    Price money NOT NULL,
    CONSTRAINT PK_OrderLines PRIMARY KEY CLUSTERED (OrderID, LineNumber),
    CONSTRAINT FK_OrderLines_Orders FOREIGN KEY (OrderID) REFERENCES dbo.Orders (OrderID) ON DELETE CASCADE,
    CONSTRAINT FK_OrderLines_Products FOREIGN KEY (ProductID) REFERENCES dbo.Products (ProductID)
);

CREATE TABLE sales.Invoices (
    InvoiceID int NOT NULL,
    OrderID int NOT NULL,
    Amount decimal(10,2) NOT NULL,
    ValidFrom datetime2(7) GENERATED ALWAYS AS ROW START HIDDEN NOT NULL,
    ValidTo datetime2(7) GENERATED ALWAYS AS ROW END HIDDEN NOT NULL,
    PERIOD FOR SYSTEM_TIME (ValidFrom, ValidTo),
    CONSTRAINT PK_Invoices PRIMARY KEY CLUSTERED (InvoiceID)
) WITH (SYSTEM_VERSIONING = ON (HISTORY_TABLE = sales.InvoicesHistory));

CREATE TABLE audit.Changes (
    ChangeID bigint IDENTITY(1,1) NOT NULL,
    TableName sysname NOT NULL,
    ChangedAt datetime2(7) NOT NULL,
    LoginName sysname NOT NULL,
    CONSTRAINT PK_Changes PRIMARY KEY CLUSTERED (ChangeID)
);

CREATE SEQUENCE dbo.OrderNumbers AS int START WITH 1000 INCREMENT BY 1;

CREATE SYNONYM dbo.Pets FOR dbo.Products;
EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'Points to dbo.Products',
    @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'SYNONYM', @level1name = N'Pets';
GO

-- pugshop: rows (before the audit trigger, so audit.Changes starts empty)

SET IDENTITY_INSERT dbo.Customers ON;
INSERT INTO dbo.Customers (CustomerID, Name, Email, City, CreatedAt) VALUES
    (1, N'Ann Lee', N'ann@pugshop.example', N'Portland', '2026-01-04T09:12:00.0000000'),
    (2, N'Sam Ortiz', N'sam@pugshop.example', N'Austin', '2026-01-09T16:40:12.5000000'),
    (3, N'Mei Chen', NULL, N'Seattle', '2026-02-14T11:03:45.0000000'),
    (4, N'Biscuit Fan Club', N'club@pugshop.example', N'Denver', '2026-03-01T08:00:00.0000000'),
    (5, N'Noodle' + NCHAR(8217) + N's Owner', N'noodle@pugshop.example', NULL, '2026-03-22T19:27:31.2500000');
SET IDENTITY_INSERT dbo.Customers OFF;

SET IDENTITY_INSERT dbo.Products ON;
INSERT INTO dbo.Products (ProductID, Name, Price, InStock) VALUES
    (1, N'Pug Harness', 24.99, 1),
    (2, N'Squeaky Bone', 8.50, 1),
    (3, N'Pug Bed', 89.00, 0),
    (4, N'Treat Jar', 19.99, 1),
    (5, N'Raincoat', 40.00, 1);
SET IDENTITY_INSERT dbo.Products OFF;

SET IDENTITY_INSERT dbo.Orders ON;
INSERT INTO dbo.Orders (OrderID, CustomerID, OrderedAt, Status, Total, Note) VALUES
    (1, 1, '2026-02-01T10:00:00.0000000', N'shipped', 54.97, NULL),
    (2, 2, '2026-02-03T12:30:00.0000000', N'shipped', 19.99, N'Leave it with the neighbor.'),
    (3, 1, '2026-03-11T09:45:00.0000000', N'new', 129.00, NULL),
    (4, 4, '2026-03-12T14:05:00.0000000', N'paid', 8.50, NULL),
    (5, 3, '2026-03-30T17:20:00.0000000', N'new', 42.00, N'A gift: please wrap it.');
SET IDENTITY_INSERT dbo.Orders OFF;
GO

-- pugshop: the trigger, the view and the routines

CREATE TRIGGER dbo.TR_Orders_Audit ON dbo.Orders AFTER INSERT, UPDATE AS
BEGIN
    SET NOCOUNT ON;
    INSERT INTO audit.Changes (TableName, ChangedAt, LoginName) SELECT N'Orders', SYSUTCDATETIME(), SUSER_SNAME();
END;
GO

CREATE VIEW dbo.ActiveCustomers
AS
SELECT c.CustomerID, c.Name, c.Email
FROM dbo.Customers AS c
WHERE EXISTS (SELECT 1 FROM dbo.Orders AS o WHERE o.CustomerID = c.CustomerID);
GO

CREATE PROCEDURE dbo.usp_PlaceOrder
    @CustomerID int,
    @ProductID int,
    @Quantity int = 1
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Price money = (SELECT Price FROM dbo.Products WHERE ProductID = @ProductID);
    IF @Price IS NULL
        THROW 50001, N'There is no product with that ID.', 1;
    BEGIN TRANSACTION;
    INSERT INTO dbo.Orders (CustomerID, Total) VALUES (@CustomerID, @Price * @Quantity);
    DECLARE @OrderID int = SCOPE_IDENTITY();
    INSERT INTO dbo.OrderLines (OrderID, LineNumber, ProductID, Quantity, Price) VALUES (@OrderID, 1, @ProductID, @Quantity, @Price);
    COMMIT TRANSACTION;
    SELECT @OrderID AS OrderID;
END;
GO

CREATE FUNCTION dbo.fn_OrderTotal (@OrderID int)
RETURNS decimal(10,2)
AS
BEGIN
    RETURN (SELECT COALESCE(SUM(Quantity * Price), 0) FROM dbo.OrderLines WHERE OrderID = @OrderID);
END;
GO
DECLARE @description nvarchar(100) = N'The order' + NCHAR(8217) + N's lines, added up';
EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = @description,
    @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'FUNCTION', @level1name = N'fn_OrderTotal';
GO

CREATE FUNCTION dbo.fn_CustomerOrders (@CustomerID int)
RETURNS TABLE
AS
RETURN (SELECT OrderID, OrderedAt, Status, Total FROM dbo.Orders WHERE CustomerID = @CustomerID);
GO

-- analytics

USE analytics;
GO
CREATE TABLE dbo.PageViews (
    ViewID bigint IDENTITY(1,1) NOT NULL,
    Path nvarchar(400) NOT NULL,
    ViewedAt datetime2(3) NOT NULL,
    CONSTRAINT PK_PageViews PRIMARY KEY CLUSTERED (ViewID)
);

-- A heap: no key, so its rows are found by all their values.
CREATE TABLE dbo.StoreVisits (
    VisitedOn date NOT NULL,
    Visitor nvarchar(60) NOT NULL,
    Pets int NOT NULL CONSTRAINT DF_StoreVisits_Pets DEFAULT ((1)),
    Notes nvarchar(max) NULL,
    Label AS (Visitor + N' (' + CONVERT(nvarchar(10), Pets) + N')')
);
EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'Who came into the shop',
    @level0type = N'SCHEMA', @level0name = N'dbo', @level1type = N'TABLE', @level1name = N'StoreVisits';

-- System-versioned, with the period columns in SELECT *.
CREATE TABLE dbo.Prices (
    PriceID int IDENTITY(1,1) NOT NULL,
    ProductID int NOT NULL,
    Price money NOT NULL,
    ValidFrom datetime2(7) GENERATED ALWAYS AS ROW START NOT NULL,
    ValidTo datetime2(7) GENERATED ALWAYS AS ROW END NOT NULL,
    PERIOD FOR SYSTEM_TIME (ValidFrom, ValidTo),
    CONSTRAINT PK_Prices PRIMARY KEY CLUSTERED (PriceID)
) WITH (SYSTEM_VERSIONING = ON (HISTORY_TABLE = dbo.PricesHistory));
GO

INSERT INTO dbo.StoreVisits (VisitedOn, Visitor, Pets, Notes) VALUES
    ('2026-03-02', N'Ann Lee', 2, N'Bought a raincoat.'),
    ('2026-03-02', N'Sam Ortiz', 1, NULL),
    ('2026-03-05', N'Mei Chen', 3, N'Asked about pug beds.');

INSERT INTO dbo.Prices (ProductID, Price) VALUES (1, 24.99), (2, 8.50);
GO
