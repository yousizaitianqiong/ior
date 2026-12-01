#include <limits.h>
#include <mpi.h>
#include <stdio.h>
#include <stdlib.h>
#include "ior.h"

/* Record the library results on the process that actually received them. */
int main(int argc, char **argv)
{
    int rank, size, name_length;
    char host[MPI_MAX_PROCESSOR_NAME];
    char path[PATH_MAX];
    const char *directory = getenv("IOR_OBSERVATIONS");

    MPI_Init(&argc, &argv);
    MPI_Comm_rank(MPI_COMM_WORLD, &rank);
    MPI_Comm_size(MPI_COMM_WORLD, &size);
    MPI_Get_processor_name(host, &name_length);
    if (directory == NULL || name_length >= MPI_MAX_PROCESSOR_NAME)
        MPI_Abort(MPI_COMM_WORLD, 10);
    host[name_length] = '\0';
    int length = snprintf(path, sizeof(path), "%s/rank-%d.tsv", directory, rank);
    if (length < 0 || (size_t)length >= sizeof(path))
        MPI_Abort(MPI_COMM_WORLD, 11);

    IOR_test_t *test = ior_run(argc, argv, MPI_COMM_WORLD, stdout);
    if (test == NULL || test->next != NULL || test->results == NULL ||
        test->params.repetitions != 1)
        MPI_Abort(MPI_COMM_WORLD, 12);
    IOR_results_t *result = test->results;
    FILE *file = fopen(path, "wx");
    if (file == NULL)
        MPI_Abort(MPI_COMM_WORLD, 13);
    fprintf(file, "rank\tsize\thost\tapi\ttasks\tfpp\twrite\tcheck_write\tcheck_read\terrors\texpected\twrite_stat\twrite_xfer\tread_stat\tread_xfer\n");
    fprintf(file, "%d\t%d\t%s\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%lld\t%lld\t%lld\t%lld\t%lld\n",
            rank, size, host, test->params.api, test->params.numTasks,
            test->params.filePerProc, test->params.writeFile, test->params.checkWrite,
            test->params.checkRead, result->errors, (long long)test->params.expectedAggFileSize,
            test->params.writeFile ? (long long)result->write.aggFileSizeFromStat : -1LL,
            test->params.writeFile ? (long long)result->write.aggFileSizeFromXfer : -1LL,
            (long long)result->read.aggFileSizeFromStat, (long long)result->read.aggFileSizeFromXfer);
    if (fclose(file) != 0)
        MPI_Abort(MPI_COMM_WORLD, 14);
    free(test->params.platform);
    free(test->results);
    free(test);
    MPI_Finalize();
    return 0;
}
