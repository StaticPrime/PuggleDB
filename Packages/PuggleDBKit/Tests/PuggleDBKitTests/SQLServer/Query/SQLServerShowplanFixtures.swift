import Foundation

/// Showplan XML for the plan tests. The `written…` plans are small ones written by hand to the showplan schema (1.564),
/// each showing one thing; the `server…` plans are what SQL Server 2022 and 2025 sent for the queries beside them.
enum SQLServerShowplanFixtures {
    /// An estimated plan: a nested loops join of a scan and a seek, with a missing index, a warning and a parameter.
    static let writtenJoin = #"""
        <ShowPlanXML xmlns="http://schemas.microsoft.com/sqlserver/2004/07/showplan" Version="1.564" Build="16.0.4135.4">
          <BatchSequence>
            <Batch>
              <Statements>
                <StmtSimple StatementCompId="1" StatementEstRows="12.5" StatementId="1" StatementOptmLevel="FULL" CardinalityEstimationModelVersion="160" StatementSubTreeCost="0.0563" StatementText="SELECT o.id, c.name FROM dbo.Orders o JOIN dbo.Customers c ON c.id = o.customer_id WHERE o.total &gt; @p" StatementType="SELECT" QueryHash="0x8A5E2B7C1D3F4E60" QueryPlanHash="0x1F2E3D4C5B6A7980" RetrievedFromCache="false" StatementOptmEarlyAbortReason="GoodEnoughPlanFound">
                  <StatementSetOptions ANSI_NULLS="true" ANSI_PADDING="true" ANSI_WARNINGS="true" ARITHABORT="true" CONCAT_NULL_YIELDS_NULL="true" NUMERIC_ROUNDABORT="false" QUOTED_IDENTIFIER="true" />
                  <QueryPlan DegreeOfParallelism="1" CachedPlanSize="32" CompileTime="3" CompileCPU="3" CompileMemory="280">
                    <MissingIndexes>
                      <MissingIndexGroup Impact="85.123">
                        <MissingIndex Database="[shop]" Schema="[dbo]" Table="[Orders]">
                          <ColumnGroup Usage="INEQUALITY">
                            <Column Name="[total]" ColumnId="3" />
                          </ColumnGroup>
                          <ColumnGroup Usage="INCLUDE">
                            <Column Name="[customer_id]" ColumnId="2" />
                          </ColumnGroup>
                        </MissingIndex>
                      </MissingIndexGroup>
                      <MissingIndexGroup Impact="85.123">
                        <MissingIndex Database="[shop]" Schema="[dbo]" Table="[Orders]">
                          <ColumnGroup Usage="INEQUALITY">
                            <Column Name="[total]" ColumnId="3" />
                          </ColumnGroup>
                          <ColumnGroup Usage="INCLUDE">
                            <Column Name="[customer_id]" ColumnId="2" />
                          </ColumnGroup>
                        </MissingIndex>
                      </MissingIndexGroup>
                    </MissingIndexes>
                    <Warnings>
                      <PlanAffectingConvert ConvertIssue="Seek Plan" Expression="CONVERT_IMPLICIT(nvarchar(20),[o].[code],0)=[@code]" />
                    </Warnings>
                    <MemoryGrantInfo SerialRequiredMemory="0" SerialDesiredMemory="0" />
                    <OptimizerHardwareDependentProperties EstimatedAvailableMemoryGrant="104857" EstimatedPagesCached="26214" EstimatedAvailableDegreeOfParallelism="2" MaxCompileMemory="2000" />
                    <RelOp NodeId="0" PhysicalOp="Nested Loops" LogicalOp="Inner Join" EstimateRows="12.5" EstimateIO="0" EstimateCPU="5.225E-05" AvgRowSize="65" EstimatedTotalSubtreeCost="0.0563" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">
                      <OutputList>
                        <ColumnReference Database="[shop]" Schema="[dbo]" Table="[Orders]" Alias="[o]" Column="id" />
                        <ColumnReference Database="[shop]" Schema="[dbo]" Table="[Customers]" Alias="[c]" Column="name" />
                      </OutputList>
                      <NestedLoops Optimized="0">
                        <OuterReferences>
                          <ColumnReference Database="[shop]" Schema="[dbo]" Table="[Orders]" Alias="[o]" Column="customer_id" />
                        </OuterReferences>
                        <RelOp NodeId="1" PhysicalOp="Clustered Index Scan" LogicalOp="Clustered Index Scan" EstimateRows="12.5" EstimatedRowsRead="1000" EstimateIO="0.0127" EstimateCPU="0.0012" AvgRowSize="23" EstimatedTotalSubtreeCost="0.0139" TableCardinality="1000" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">
                          <OutputList>
                            <ColumnReference Database="[shop]" Schema="[dbo]" Table="[Orders]" Alias="[o]" Column="id" />
                            <ColumnReference Database="[shop]" Schema="[dbo]" Table="[Orders]" Alias="[o]" Column="customer_id" />
                          </OutputList>
                          <IndexScan Ordered="0" ForcedIndex="0" ForceScan="0" NoExpandHint="0" Storage="RowStore">
                            <DefinedValues>
                              <DefinedValue>
                                <ColumnReference Database="[shop]" Schema="[dbo]" Table="[Orders]" Alias="[o]" Column="id" />
                              </DefinedValue>
                            </DefinedValues>
                            <Object Database="[shop]" Schema="[dbo]" Table="[Orders]" Index="[PK_Orders]" Alias="[o]" IndexKind="Clustered" Storage="RowStore" />
                            <Predicate>
                              <ScalarOperator ScalarString="[shop].[dbo].[Orders].[total] as [o].[total]&gt;[@p]">
                                <Compare CompareOp="GT">
                                  <ScalarOperator>
                                    <Identifier>
                                      <ColumnReference Database="[shop]" Schema="[dbo]" Table="[Orders]" Alias="[o]" Column="total" />
                                    </Identifier>
                                  </ScalarOperator>
                                  <ScalarOperator>
                                    <Identifier>
                                      <ColumnReference Column="@p" />
                                    </Identifier>
                                  </ScalarOperator>
                                </Compare>
                              </ScalarOperator>
                            </Predicate>
                          </IndexScan>
                        </RelOp>
                        <RelOp NodeId="2" PhysicalOp="Clustered Index Seek" LogicalOp="Clustered Index Seek" EstimateRows="1" EstimateIO="0.003125" EstimateCPU="0.0001581" AvgRowSize="53" EstimatedTotalSubtreeCost="0.0423" TableCardinality="200" Parallel="0" EstimateRebinds="11.5" EstimateRewinds="0" EstimatedExecutionMode="Row">
                          <OutputList>
                            <ColumnReference Database="[shop]" Schema="[dbo]" Table="[Customers]" Alias="[c]" Column="name" />
                          </OutputList>
                          <IndexScan Ordered="1" ScanDirection="FORWARD" ForcedIndex="0" ForceSeek="0" ForceScan="0" NoExpandHint="0" Storage="RowStore">
                            <Object Database="[shop]" Schema="[dbo]" Table="[Customers]" Index="[PK_Customers]" Alias="[c]" IndexKind="Clustered" Storage="RowStore" />
                            <SeekPredicates>
                              <SeekPredicateNew>
                                <SeekKeys>
                                  <Prefix ScanType="EQ">
                                    <RangeColumns>
                                      <ColumnReference Database="[shop]" Schema="[dbo]" Table="[Customers]" Alias="[c]" Column="id" />
                                    </RangeColumns>
                                    <RangeExpressions>
                                      <ScalarOperator ScalarString="[shop].[dbo].[Orders].[customer_id] as [o].[customer_id]">
                                        <Identifier>
                                          <ColumnReference Database="[shop]" Schema="[dbo]" Table="[Orders]" Alias="[o]" Column="customer_id" />
                                        </Identifier>
                                      </ScalarOperator>
                                    </RangeExpressions>
                                  </Prefix>
                                </SeekKeys>
                              </SeekPredicateNew>
                            </SeekPredicates>
                          </IndexScan>
                        </RelOp>
                      </NestedLoops>
                    </RelOp>
                    <ParameterList>
                      <ColumnReference Column="@p" ParameterDataType="decimal(10,2)" ParameterCompiledValue="(100.00)" />
                    </ParameterList>
                  </QueryPlan>
                </StmtSimple>
              </Statements>
            </Batch>
          </BatchSequence>
        </ShowPlanXML>
        """#

    /// An actual plan that ran on two threads: a gather, a hash aggregate that spilled, and a heap scan.
    static let writtenParallelActual = #"""
        <ShowPlanXML xmlns="http://schemas.microsoft.com/sqlserver/2004/07/showplan" Version="1.564" Build="16.0.4135.4">
          <BatchSequence>
            <Batch>
              <Statements>
                <StmtSimple StatementText="SELECT COUNT(*) FROM dbo.Big GROUP BY grp" StatementId="1" StatementCompId="1" StatementType="SELECT" StatementSubTreeCost="12.5" StatementEstRows="1" StatementOptmLevel="FULL">
                  <QueryPlan DegreeOfParallelism="2" MemoryGrant="1056" CachedPlanSize="40" CompileTime="2" CompileCPU="2" CompileMemory="300">
                    <ThreadStat Branches="1" UsedThreads="2">
                      <ThreadReservation NodeId="0" ReservedThreads="2" />
                    </ThreadStat>
                    <MemoryGrantInfo SerialRequiredMemory="512" SerialDesiredMemory="544" RequiredMemory="1024" DesiredMemory="1056" RequestedMemory="1056" GrantWaitTime="0" GrantedMemory="1056" MaxUsedMemory="1056" MaxQueryMemory="200000" />
                    <WaitStats>
                      <Wait WaitType="CXPACKET" WaitTimeMs="3" WaitCount="4" />
                      <Wait WaitType="SOS_SCHEDULER_YIELD" WaitTimeMs="9" WaitCount="2" />
                    </WaitStats>
                    <QueryTimeStats CpuTime="40" ElapsedTime="25" />
                    <RelOp NodeId="0" PhysicalOp="Parallelism" LogicalOp="Gather Streams" EstimateRows="2" EstimateIO="0" EstimateCPU="0.0285" AvgRowSize="11" EstimatedTotalSubtreeCost="12.5" Parallel="1" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">
                      <OutputList />
                      <RunTimeInformation>
                        <RunTimeCountersPerThread Thread="0" ActualRows="2" ActualEndOfScans="1" ActualExecutions="1" ActualElapsedms="24" ActualCPUms="0" ActualExecutionMode="Row" />
                      </RunTimeInformation>
                      <Parallelism>
                        <RelOp NodeId="1" PhysicalOp="Hash Match" LogicalOp="Aggregate" EstimateRows="2" EstimateIO="0" EstimateCPU="0.4" AvgRowSize="11" EstimatedTotalSubtreeCost="12.4" Parallel="1" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">
                          <OutputList />
                          <Warnings>
                            <SpillToTempDb SpillLevel="1" SpilledThreadCount="2" />
                            <HashSpillDetails GrantedMemoryKb="1024" UsedMemoryKb="1024" WritesToTempDb="128" ReadsFromTempDb="96" />
                          </Warnings>
                          <MemoryFractions Input="1" Output="1" />
                          <RunTimeInformation>
                            <RunTimeCountersPerThread Thread="2" ActualRows="1" ActualEndOfScans="1" ActualExecutions="1" ActualElapsedms="20" ActualCPUms="18" ActualScans="0" ActualLogicalReads="0" ActualExecutionMode="Row" />
                            <RunTimeCountersPerThread Thread="1" ActualRows="1" ActualEndOfScans="1" ActualExecutions="1" ActualElapsedms="22" ActualCPUms="19" ActualScans="0" ActualLogicalReads="0" ActualExecutionMode="Row" />
                            <RunTimeCountersPerThread Thread="0" ActualRows="0" ActualEndOfScans="0" ActualExecutions="0" />
                          </RunTimeInformation>
                          <Hash>
                            <DefinedValues />
                            <HashKeysBuild>
                              <ColumnReference Database="[shop]" Schema="[dbo]" Table="[Big]" Column="grp" />
                            </HashKeysBuild>
                            <RelOp NodeId="2" PhysicalOp="Table Scan" LogicalOp="Table Scan" EstimateRows="100000" EstimatedRowsRead="100000" EstimateIO="11" EstimateCPU="1" AvgRowSize="11" EstimatedTotalSubtreeCost="12" TableCardinality="100000" Parallel="1" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Row">
                              <OutputList />
                              <RunTimeInformation>
                                <RunTimeCountersPerThread Thread="2" ActualRows="49000" ActualRowsRead="49000" ActualEndOfScans="1" ActualExecutions="1" ActualElapsedms="10" ActualCPUms="9" ActualScans="1" ActualLogicalReads="400" ActualPhysicalReads="0" ActualReadAheads="0" ActualLobLogicalReads="0" ActualExecutionMode="Row" />
                                <RunTimeCountersPerThread Thread="1" ActualRows="51000" ActualRowsRead="51000" ActualEndOfScans="1" ActualExecutions="1" ActualElapsedms="12" ActualCPUms="11" ActualScans="1" ActualLogicalReads="420" ActualPhysicalReads="0" ActualReadAheads="0" ActualLobLogicalReads="0" ActualExecutionMode="Row" />
                                <RunTimeCountersPerThread Thread="0" ActualRows="0" ActualEndOfScans="0" ActualExecutions="0" />
                              </RunTimeInformation>
                              <TableScan Ordered="0" ForcedIndex="0" ForceScan="0" NoExpandHint="0" Storage="RowStore">
                                <Object Database="[shop]" Schema="[dbo]" Table="[Big]" IndexKind="Heap" Storage="RowStore" />
                              </TableScan>
                            </RelOp>
                          </Hash>
                        </RelOp>
                      </Parallelism>
                    </RelOp>
                  </QueryPlan>
                </StmtSimple>
              </Statements>
            </Batch>
          </BatchSequence>
        </ShowPlanXML>
        """#

    /// A batch of many kinds of statement: an IF with a key lookup in its condition and a columnstore scan in its THEN, a
    /// PRINT in its ELSE, a cursor, and a USE.
    static let writtenStatements = #"""
        <?xml version="1.0" encoding="utf-16"?>
        <ShowPlanXML xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema" Version="1.539" Build="15.0.2000.5" xmlns="http://schemas.microsoft.com/sqlserver/2004/07/showplan">
          <BatchSequence>
            <Batch>
              <Statements>
                <StmtCond StatementCompId="1" StatementId="1" StatementText="IF EXISTS (SELECT 1 FROM dbo.Orders WHERE id = 1)&#xD;&#xA;" StatementType="COND" StatementSubTreeCost="0.0032831">
                  <Condition>
                    <QueryPlan CachedPlanSize="16" CompileTime="1">
                      <RelOp NodeId="0" PhysicalOp="Nested Loops" LogicalOp="Left Semi Join" EstimateRows="1" EstimateIO="0" EstimateCPU="4.18E-06" AvgRowSize="9" EstimatedTotalSubtreeCost="0.0032831" Parallel="0" EstimateRebinds="0" EstimateRewinds="0">
                        <OutputList />
                        <NestedLoops Optimized="0">
                          <RelOp NodeId="1" PhysicalOp="Constant Scan" LogicalOp="Constant Scan" EstimateRows="1" EstimateIO="0" EstimateCPU="1.157E-06" AvgRowSize="9" EstimatedTotalSubtreeCost="1.157E-06" Parallel="0" EstimateRebinds="0" EstimateRewinds="0">
                            <OutputList />
                            <ConstantScan />
                          </RelOp>
                          <RelOp NodeId="2" PhysicalOp="Clustered Index Seek" LogicalOp="Clustered Index Seek" EstimateRows="1" EstimateIO="0.003125" EstimateCPU="0.0001581" AvgRowSize="9" EstimatedTotalSubtreeCost="0.0032831" Parallel="0" EstimateRebinds="0" EstimateRewinds="0">
                            <OutputList />
                            <IndexScan Ordered="1" Lookup="1" ScanDirection="FORWARD" ForcedIndex="0" ForceSeek="0" ForceScan="0" NoExpandHint="0" Storage="RowStore">
                              <Object Database="[shop]" Schema="[dbo]" Table="[Orders]" Index="[PK_Orders]" IndexKind="Clustered" Storage="RowStore" />
                            </IndexScan>
                          </RelOp>
                        </NestedLoops>
                      </RelOp>
                    </QueryPlan>
                  </Condition>
                  <Then>
                    <Statements>
                      <StmtSimple StatementCompId="2" StatementId="2" StatementText="SELECT * FROM dbo.Sales" StatementType="SELECT" StatementSubTreeCost="0.5">
                        <QueryPlan CachedPlanSize="24">
                          <RelOp NodeId="0" PhysicalOp="Index Scan" LogicalOp="Index Scan" EstimateRows="5000" EstimateIO="0.1" EstimateCPU="0.4" AvgRowSize="40" EstimatedTotalSubtreeCost="0.5" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" EstimatedExecutionMode="Batch">
                            <OutputList />
                            <IndexScan Ordered="0" ForcedIndex="0" ForceScan="0" NoExpandHint="0" Storage="ColumnStore">
                              <Object Database="[shop]" Schema="[dbo]" Table="[Sales]" Index="[NCCI_Sales]" IndexKind="NonClusteredColumnStore" Storage="ColumnStore" />
                            </IndexScan>
                          </RelOp>
                        </QueryPlan>
                      </StmtSimple>
                    </Statements>
                  </Then>
                  <Else>
                    <Statements>
                      <StmtSimple StatementCompId="3" StatementId="3" StatementText="PRINT 'none'" StatementType="PRINT" />
                    </Statements>
                  </Else>
                </StmtCond>
                <StmtCursor StatementCompId="4" StatementId="4" StatementText="DECLARE c CURSOR FOR SELECT id FROM dbo.Orders" StatementType="DECLARE CURSOR" StatementSubTreeCost="0.01">
                  <CursorPlan CursorName="c" CursorActualType="Dynamic" CursorRequestedType="Dynamic" CursorConcurrency="Optimistic" ForwardOnly="false">
                    <Operation OperationType="FetchQuery">
                      <QueryPlan CachedPlanSize="8">
                        <RelOp NodeId="0" PhysicalOp="Clustered Index Scan" LogicalOp="Clustered Index Scan" EstimateRows="1000" EstimateIO="0.008" EstimateCPU="0.002" AvgRowSize="11" EstimatedTotalSubtreeCost="0.01" Parallel="0" EstimateRebinds="0" EstimateRewinds="0">
                          <OutputList />
                          <IndexScan Ordered="1" ScanDirection="FORWARD" ForcedIndex="0" ForceScan="0" NoExpandHint="0" Storage="RowStore">
                            <Object Database="[shop]" Schema="[dbo]" Table="[Orders]" Index="[PK_Orders]" IndexKind="Clustered" Storage="RowStore" />
                          </IndexScan>
                        </RelOp>
                      </QueryPlan>
                    </Operation>
                  </CursorPlan>
                </StmtCursor>
                <StmtUseDb StatementCompId="5" StatementId="5" StatementText="USE shop" StatementType="USE DATABASE" Database="[shop]" />
              </Statements>
            </Batch>
          </BatchSequence>
        </ShowPlanXML>
        """#

    /// A plan whose operator the reader doesn’t know, with an attribute no schema has, from a server not yet released.
    static let writtenUnknown = #"""
        <ShowPlanXML xmlns="http://schemas.microsoft.com/sqlserver/2004/07/showplan" Version="9.9" Build="99.0.1.1">
          <BatchSequence>
            <Batch>
              <Statements>
                <StmtSimple StatementText="SELECT TOP (5) * FROM dbo.Docs ORDER BY VECTOR_DISTANCE('cosine', v, @q)" StatementId="1" StatementCompId="1" StatementType="SELECT" StatementSubTreeCost="1.25" FutureAttribute="yes">
                  <QueryPlan CachedPlanSize="16">
                    <FutureElement Kind="new" />
                    <RelOp NodeId="0" PhysicalOp="Quantum Seek" LogicalOp="Quantum Seek" EstimateRows="5" EstimateIO="1" EstimateCPU="0.25" AvgRowSize="100" EstimatedTotalSubtreeCost="1.25" Parallel="0" EstimateRebinds="0" EstimateRewinds="0" FutureRelOpAttribute="42">
                      <OutputList />
                      <QuantumSeek Strength="11">
                        <Object Database="[shop]" Schema="[dbo]" Table="[Docs]" Index="[VI_Docs]" />
                      </QuantumSeek>
                    </RelOp>
                  </QueryPlan>
                </StmtSimple>
              </Statements>
            </Batch>
          </BatchSequence>
        </ShowPlanXML>
        """#
}
