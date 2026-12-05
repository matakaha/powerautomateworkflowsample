using System;
using Microsoft.Xrm.Sdk;
using Microsoft.Xrm.Sdk.Query;

namespace TransactionProbe
{
    public sealed class TransactionProbePlugin : PluginBase
    {
        private const string StateTable = "wfprobe_transactionstate";
        private const string StateValueColumn = "wfprobe_value";
        private const string HistoryTable = "wfprobe_transactionhistory";
        private const string HistoryStateIdColumn = "wfprobe_stateid";
        private const string HistoryValueColumn = "wfprobe_value";

        public TransactionProbePlugin(string unsecureConfiguration, string secureConfiguration)
            : base(typeof(TransactionProbePlugin))
        {
        }

        protected override void ExecuteDataversePlugin(ILocalPluginContext localPluginContext)
        {
            var context = localPluginContext.PluginExecutionContext;

            if (!context.InputParameters.TryGetValue("StateId", out var stateIdValue) || !(stateIdValue is Guid stateId))
            {
                throw new InvalidPluginExecutionException("StateId must be supplied as a GUID.");
            }

            if (!context.InputParameters.TryGetValue("FailAfterStateUpdate", out var failValue) || !(failValue is bool failAfterStateUpdate))
            {
                throw new InvalidPluginExecutionException("FailAfterStateUpdate must be supplied as a Boolean.");
            }

            if (!context.InputParameters.TryGetValue("FailAfterHistoryCreate", out var historyFailValue) || !(historyFailValue is bool failAfterHistoryCreate))
            {
                throw new InvalidPluginExecutionException("FailAfterHistoryCreate must be supplied as a Boolean.");
            }

            var service = localPluginContext.PluginUserService;
            var state = service.Retrieve(StateTable, stateId, new ColumnSet(StateValueColumn));
            if (!state.Attributes.TryGetValue(StateValueColumn, out var currentValue) || !(currentValue is int stateValue))
            {
                throw new InvalidPluginExecutionException("The verification state record is missing its integer value.");
            }

            var nextValue = checked(stateValue + 1);
            var stateUpdate = new Entity(StateTable, stateId)
            {
                [StateValueColumn] = nextValue,
            };
            service.Update(stateUpdate);

            if (failAfterStateUpdate)
            {
                throw new InvalidPluginExecutionException("Intentional transaction probe failure after the state update.");
            }

            var history = new Entity(HistoryTable)
            {
                ["wfprobe_name"] = System.Guid.NewGuid().ToString("N"),
                [HistoryStateIdColumn] = stateId.ToString("D"),
                [HistoryValueColumn] = nextValue,
            };
            service.Create(history);

            if (failAfterHistoryCreate)
            {
                throw new InvalidPluginExecutionException("Intentional transaction probe failure after the history creation.");
            }

            context.OutputParameters["IsInTransaction"] = context.IsInTransaction;
            localPluginContext.Trace($"Transaction probe completed. IsInTransaction={context.IsInTransaction}, StateId={stateId}, Value={nextValue}");
        }
    }
}
